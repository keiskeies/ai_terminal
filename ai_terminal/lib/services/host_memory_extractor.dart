import 'dart:convert';

import '../core/db_init.dart';
import '../core/secret_redactor.dart';
import '../models/host_memory_candidate.dart';
import '../models/host_memory.dart';
import 'agent_logger.dart';
import 'daos.dart';
import 'host_memory_rules.dart';
import '../utils/audit_logger.dart';

/// 从任务痕迹抽取记忆候选。
///
/// 抽的是**确定性信号**，不在这里调用任何模型：
/// - 本次任务实际执行过的命令里，成功且发生文件/服务变更的条目
///   （来自 `change_records`，按 taskId 关联）→ 提炼部署/项目事实；
/// - 用户明确说过"记住/以后都/固定用"的约束（来自对话）→ 由调用方传入。
///
/// 为什么不用模型抽取：抽取发生在任务结束的热路径上，再发一次模型调用会
/// 拖慢收尾、增加费用，且引入"用模型判断模型"的不确定性。确定性信号
/// 覆盖了最高价值的事实（部署路径、发布命令），剩余语义事实由模型在任务
/// 中主动 `memory_remember` 补足。模型抽取作为 P2 可选项，见设计文档 §14。
class HostMemoryExtractor {
  const HostMemoryExtractor._();

  /// 从变更台账抽取候选。返回去重后的候选列表（≤ 上限）。
  ///
  /// [hostId]、[taskId] 必须来自已完成的具体任务（R3：不能用 activeHostId）。
  static Future<List<HostMemoryCandidate>> fromChangeRecords({
    required String hostId,
    required String taskId,
    DateTime? now,
  }) async {
    // 与 AuditLogsDao.add 同口径：DAO 有测试注入的库时，DbInit 未初始化也照跑。
    // 否则这条链路在单测里永远返回空，"失败任务不抽候选"这类断言就成了空转。
    if (!DbInit.isInitialized && ChangeRecordsDao.databaseOverride == null) {
      return const [];
    }

    final records = await ChangeRecordsDao.getByHost(hostId, limit: 200);
    final mine = records
        .where((r) => r.taskId == taskId && r.success && !r.rolledBack)
        .toList(growable: false);
    if (mine.isEmpty) return const [];

    final out = <HostMemoryCandidate>[];
    final seenKeys = <String>{};

    for (final r in mine) {
      final candidate = _deploymentCandidateFromRecord(r.command);
      if (candidate == null) continue;
      if (!seenKeys.add(candidate.memKey)) continue;
      out.add(candidate);
      if (out.length >= HostMemoryRules.maxAutoExtractedCandidates) break;
    }
    return out;
  }

  /// 候选正文的前缀标签。
  ///
  /// 依据：候选正文取自命令原文，直接展示时用户分不清"这是发布命令"还是
  /// "这是随便一条命令"；加标签把它说成一条事实（与 kind=deployment 对齐）。
  /// 长度计入 [_contentBudget]，见那里。
  static const String _deploymentLabel = '发布用到：';

  /// 命令正文可占的字符数。
  ///
  /// 必须扣掉标签：早先版本按 `maxContentChars` 截命令，再拼上标签，于是
  /// 卡片上一个看起来完全正常的候选，用户勾选后被 commit 以"内容过长
  /// （505 字符 > 500）"退回。候选卡允许用户逐条编辑，让人为一个自己
  /// 没写错的长度问题去改写，是最差的返工。
  static int get _contentBudget =>
      HostMemoryRules.maxContentChars - _deploymentLabel.length;

  /// 从一条命令推断"部署方式"这类高价值事实。
  ///
  /// 只认**明确的发布/构建动作**，不把所有命令都当成事实——否则一次
  /// 普通的 `ls` 也会被沉淀成记忆，用户很快学会无视候选卡。
  /// 返回 null 表示这条命令不构成值得沉淀的事实。
  static HostMemoryCandidate? _deploymentCandidateFromRecord(String command) {
    final c = command.trim();
    if (c.isEmpty) return null;

    // 构建/发布类命令：识别出后沉淀"发布方式"
    // 模式依据：这些是运维里最常见、且"下次还会用同样方式"的动作。
    final publishPatterns = <RegExp>[
      RegExp(r'(^|\s|&&|\|\|)(git\s+pull|git\s+fetch|git\s+checkout)'),
      RegExp(r'(^|\s|&&|\|\|)(npm|pnpm|yarn)\s+(run\s+)?build'),
      RegExp(r'(^|\s|&&|\|\|)(mvn|gradle|\./gradlew)\b.*(package|assemble|build)'),
      RegExp(r'(^|\s|&&|\|\|)(docker|podman)\s+(compose\s+)?(build|up|pull)'),
      RegExp(r'(^|\s|&&|\|\|)(systemctl|service)\s+(restart|reload)\s+([\w@.-]+)'),
      RegExp(r'(^|\s|&&|\|\|)\./\S*(build|deploy|release)\w*\.sh'),
    ];
    final matched = publishPatterns.any((p) => p.hasMatch(c));
    if (!matched) return null;

    // 先按**完整命令**校验：脱敏与私钥判定必须看到全文。截断后再判会漏——
    // 切掉密钥的尾部标记或把残片留在一行摘要里，都可能让"含密钥"这件事
    // 在截断后的文本上判不出来。
    var validation = HostMemoryRules.validateContent(c);
    if (!validation.ok) {
      // 含密钥的命令不做"截断抢救"：命令前半段也许干净，但"把贴了密钥的
      // 命令截一半存进记忆"这件事本身就该整个丢掉，而不是靠"幸好密钥在
      // 第 500 字符之后"。
      if (SecretRedactor.containsKeyMaterial(c)) return null;
      // 只有"过长"值得抢救：一条 600 字符的 docker compose 长命令仍然是
      // 有效的"发布方式"事实，截成一行摘要即可。其余拒绝（空、只剩标记）
      // 截断也救不回来。
      if (c.length <= _contentBudget) return null;
      validation =
          HostMemoryRules.validateContent(_clip(c, _contentBudget));
      if (!validation.ok) return null;
    }

    // 折行在脱敏之后由 validateContent 完成；这里再把折叠留下的多余空白
    // 收成一个空格，保证候选是真正的一行摘要。
    final oneLine = validation.sanitized.replaceAll(RegExp(r'\s+'), ' ');
    final content = oneLine.length <= _contentBudget
        ? oneLine
        : _clip(oneLine, _contentBudget);

    return HostMemoryCandidate(
      kind: HostMemoryKind.deployment,
      memKey: 'deployment.command',
      content: '$_deploymentLabel$content',
      importance: HostMemoryKind.deployment.defaultImportance,
    );
  }

  /// 按字符预算截断，追加省略号且绝不切断代理对。
  ///
  /// Dart 的 String 以 UTF-16 码元索引，`substring(0, n)` 可能正好切在
  /// emoji / 生僻汉字的中间，留下一个孤立代理项——它会原样进库，之后
  /// 注入提示词时变成乱码。预算里已算上省略号的 1 个码元。
  static String _clip(String s, int budget) {
    if (s.length <= budget) return s;
    var end = budget - 1; // 末位留给省略号
    if (end <= 0) return '…';
    final code = s.codeUnitAt(end - 1);
    final isHighSurrogate = code >= 0xD800 && code <= 0xDBFF;
    if (isHighSurrogate) end -= 1;
    return '${s.substring(0, end)}…';
  }

  /// 把候选落库为真实记忆。用户在卡片上勾选后调用。
  ///
  /// 返回实际写入的条数。每条都走 [HostMemoriesDao.upsertVersioned]，
  /// 因此与既有同 key 记忆自动形成版本关系。
  ///
  /// 用户可编辑候选文本，所以正文在进入 DAO 前必须再过一遍
  /// [HostMemoryRules.validateContent]（与手动面板/memory_tools 同一口径）：
  /// - 校验不过的条目**不写入**，原因经 [onDropped] 回传给调用方展示；
  /// - 写入的是脱敏后的 sanitized 正文；
  /// - 命中指令式模式（needsReview）的条目降到
  ///   [HostMemoryRules.pendingReviewConfidence]，被 selectForInjection
  ///   硬性排除自动注入（镜像 memory_tools 的处理，不另立政策）。
  ///
  /// 作用域默认 host（只属于这台主机）。只有 [shareToGroup] 显式打开
  /// 且主机确实在非空分组时，才写成 group 作用域 —— 之前"分组非空即
  /// 共享"会把一台主机的事实泄漏给组内所有主机。即便写成 group 作用域，
  /// hostId 仍保留产出方（溯源，与 memory_tools 一致）。
  static Future<int> commit({
    required List<HostMemoryCandidate> selected,
    required String hostId,
    String? group,
    String? taskId,
    String? conversationId,
    bool shareToGroup = false,
    void Function(List<String> droppedReasons)? onDropped,
    DateTime? now,
  }) async {
    if (selected.isEmpty) return 0;
    final t = now ?? DateTime.now();
    final sharedToGroup =
        shareToGroup && group != null && group.isNotEmpty;
    final scope = sharedToGroup ? HostMemoryScope.group : HostMemoryScope.host;
    final scopeId = sharedToGroup ? group : hostId;
    final dropped = <String>[];
    var written = 0;
    for (final c in selected) {
      // 用户可能改过正文：写入前统一校验 + 脱敏，不信任卡片送来的内容。
      final validation = HostMemoryRules.validateContent(c.content);
      if (!validation.ok) {
        dropped.add('${c.memKey}: ${validation.error}');
        continue;
      }
      final memory = HostMemory(
        id: HostMemoryRules.newMemoryId(now: t),
        scope: scope,
        scopeId: scopeId,
        hostId: hostId,
        kind: c.kind,
        memKey: c.memKey,
        content: validation.sanitized,
        source: HostMemorySource.task,
        taskId: taskId,
        conversationId: conversationId,
        // 用户勾选即视为已确认（1.0）；但命中指令式模式的条目降到待复核
        // 置信度，与 memory_tools 同口径，保证不进自动注入。
        confidence: validation.needsReview
            ? HostMemoryRules.pendingReviewConfidence
            : 1.0,
        importance: c.importance,
        validFrom: t,
        validTo: HostMemoryRules.computeValidTo(
          kind: c.kind,
          explicitDays: c.expiresInDays,
          from: t,
        ),
        verifiedAt: t,
        createdAt: t,
        updatedAt: t,
      );
      try {
        await HostMemoriesDao.upsertVersioned(memory);
        written++;
      } catch (e) {
        agentLogger.warn('HostMemory', '候选落库失败(${c.memKey}): $e');
        dropped.add('${c.memKey}: 写入失败（$e）');
      }
    }
    // §4.8：批量沉淀同样留审计（一条汇总，只记数量/作用域/来源，不记正文）。
    if (written > 0) {
      await AuditLogger.log(
        hostId: hostId,
        command: 'memory_task_commit',
        safetyLevel: 'safe',
        executed: true,
        metadata: {
          'count': written,
          'scope': scope.name,
          'source': HostMemorySource.task.name,
          if (taskId != null) 'taskId': taskId,
        },
      );
    }
    if (dropped.isNotEmpty) {
      onDropped?.call(dropped);
    }
    return written;
  }

  /// 把候选编码为一行 JSON，供 UI 卡片解析。与 workflow 的 DRAFT_JSON 同风格。
  static String encodeCandidates(List<HostMemoryCandidate> list) =>
      jsonEncode(list.map((e) => e.toJson()).toList());

}