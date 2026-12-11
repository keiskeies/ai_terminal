import 'agent_tool.dart';
import 'command_executor.dart';
import 'daos.dart';
import 'executor_host.dart';
import 'host_memory_rules.dart';
import 'tool_capabilities.dart';
import '../models/host_memory.dart';
import '../utils/audit_logger.dart';
import '../utils/tool_args_parser.dart';

// ═══════════════════════════════════════════════════════════
// 主机记忆工具（memory_recall / memory_remember / memory_forget）
//
// 三个工具回答三个不同的问题，权限矩阵刻意不一样：
//   - recall  只读，进提示词/进上下文都无害 → read
//   - remember 单条写入、可逆、可见、可删，且一个任务里会调用多次 → write 但免确认
//   - forget  删掉的是跨会话事实，必须让用户看见"它要忘掉什么" → 确认
//
// 共同约束：写入路径**只**走 HostMemoryRules（校验/脱敏/指令式筛查）与
// HostMemoriesDao.upsertVersioned（版本化），不在工具层另写一套判断口径。
// ═══════════════════════════════════════════════════════════

/// 把时间格式化为 yyyy-MM-dd（记忆列表的"更新于"列）。
///
/// 手写而不引 intl.DateFormat：后者要 locale 初始化，而记忆回显出现在
/// ReAct 循环里（可能早于 l10n 就绪），不该依赖它。
String _formatDay(DateTime t) {
  final y = t.year.toString().padLeft(4, '0');
  final m = t.month.toString().padLeft(2, '0');
  final d = t.day.toString().padLeft(2, '0');
  return '$y-$m-$d';
}

/// 截断到 [max] 字符（保留尾部省略号）。
///
/// 依据：80 与 `ToolArgs.describe` 的 maxValueChars 一致 —— 一次写入的回显
/// 只需要让用户认出"记的是哪条事实"，全文回显会白白占用对话上下文预算。
String _truncate(String text, int max) =>
    text.length <= max ? text : '${text.substring(0, max)}…';

/// 记忆回显（remember 的成功行 / forget 的"原内容"行）的正文截断长度。
///
/// 依据见 [_truncate]；放在文件级而不是某个工具类里，是因为写入与删除
/// 两条回显必须一样长 —— 否则"我刚记的那条"和"它要忘的那条"在 UI 上
/// 长得不一样，用户难以对照。
const int _echoContentChars = 80;

/// 按 kind 名字解析（大小写不敏感，未知名返回 null）。
///
/// 不用 `HostMemoryKind.parse`：它把未知值静默回退成 fact，那会让模型
/// 把 `kind: deploment`（拼错）写成一条低重要度的 fact 记忆 —— 错误无声。
HostMemoryKind? _kindByName(String raw) {
  final v = raw.trim().toLowerCase();
  for (final k in HostMemoryKind.values) {
    if (k.name == v) return k;
  }
  return null;
}

String _kindListText() => HostMemoryKind.values.map((k) => k.name).join('/');

// ═══════════════════════════════════════════════════════════
// memory_recall
// ═══════════════════════════════════════════════════════════

/// 显式查询主机记忆（只读）。
///
/// 与"自动注入"的分工：注入每轮只给前 40 行/2000 字符，模型需要更早的事实、
/// 或想确认某个 key 现在怎么说时，用它主动取。
class MemoryRecallTool extends AgentTool {
  /// 默认返回条数。
  ///
  /// 依据：注入预算为 40 行，单条记忆平均 40-50 字符；20 条足以覆盖一次
  /// 排障需要的上下文，又不至于把 observation 撑到挤掉真正要执行的命令。
  static const int defaultLimit = 20;

  /// 单次返回条数上限。
  ///
  /// 依据：100 条 × ~50 字符 ≈ 5KB，是 ReAct 单步 observation 的可接受上限；
  /// 再多会明显拖慢每轮推理，且模型也读不完（R8：缓冲必须有界）。
  static const int maxLimit = 100;

  @override
  String get name => 'memory_recall';

  @override
  ToolKind get kind => ToolKind.read;

  @override
  String get description => '查询当前主机沉淀的跨会话记忆（机器角色、部署方式、依赖拓扑、'
      '事故特征、一次性事实等）。系统提示词里只注入了最相关的一小部分；'
      '需要更早的事实、或想确认某个 key 现在怎么说时用它主动查询。'
      '只读操作，无需确认。结果里不会包含凭据（写入时已脱敏）。';

  @override
  String get paramSpec => '参数列表（多行 key:value 格式）：\n'
      '  query: 关键词（可选，对内容与 key 做不区分大小写的包含匹配）\n'
      '  kind: 记忆种类（可选，逗号分隔，如 role,deployment）\n'
      '  scope: 作用域，host|group|global|all（可选，默认 all = 当前主机可见的全部）\n'
      '  limit: 返回条数（可选，默认 20，上限 100）';

  @override
  Map<String, dynamic>? toJsonSchema() => {
        'type': 'object',
        'properties': {
          'query': {
            'type': 'string',
            'description': '关键词，对 content 与 memKey 做不区分大小写的包含匹配',
          },
          'kind': {
            'type': 'string',
            'description': '记忆种类，逗号分隔：${_kindListText()}',
          },
          'scope': {
            'type': 'string',
            'enum': ['host', 'group', 'global', 'all'],
            'description': '作用域，默认 all（当前主机的 host+group+global）',
          },
          'limit': {
            'type': 'integer',
            'description': '返回条数（默认 20，上限 100）',
          },
        },
        'additionalProperties': false,
      };

  @override
  Future<ToolResult> execute({
    required CommandExecutor executor,
    required ToolArgs args,
    void Function(String message)? onProgress,
  }) async {
    final hostId = executorHostId(executor);
    final group = HostsDao.getCachedById(hostId)?.group;
    final now = DateTime.now();

    // ── 参数校验 ──────────────────────────────────────────
    final scopeName = args.getString('scope').trim().toLowerCase();
    final scope = scopeName.isEmpty ? 'all' : scopeName;
    if (!const {'host', 'group', 'global', 'all'}.contains(scope)) {
      return ToolResult.failure(
          '参数错误: scope 只能是 host|group|global|all，实际为 "$scope"');
    }

    final kindNames = args.getStringList('kind');
    final kinds = <HostMemoryKind>{};
    for (final n in kindNames) {
      final k = _kindByName(n);
      if (k == null) {
        return ToolResult.failure(
            '参数错误: 未知记忆种类 "$n"，可选值为 ${_kindListText()}');
      }
      kinds.add(k);
    }

    final query = args.getString('query').trim().toLowerCase();

    var limit = args.getInt('limit', defaultValue: defaultLimit);
    if (limit < 1) limit = 1;
    if (limit > maxLimit) limit = maxLimit;

    // ── 取数：all 走 DAO 合并，显式 scope 走缓存过滤 ──────
    // all = "当前这台主机能看到的全部"（host + 其分组 + global）；
    // 显式 host/group/global 则是"只看这一层"，用于确认某条事实到底
    // 记在哪一层（覆盖关系排查）。
    final List<HostMemory> pool;
    switch (scope) {
      case 'host':
        pool = HostMemoriesDao.activeByScope(HostMemoryScope.host, hostId);
        break;
      case 'group':
        if (group == null || group.trim().isEmpty) {
          return ToolResult.failure(
              '无法解析主机分组：当前会话（$hostId）不属于任何主机组，'
              '请改用 scope: host 或 scope: all');
        }
        pool = HostMemoriesDao.activeByScope(HostMemoryScope.group, group);
        break;
      case 'global':
        pool = HostMemoriesDao.activeByScope(
            HostMemoryScope.global, HostMemoriesDao.globalScopeId);
        break;
      default:
        pool = HostMemoriesDao.candidatesForHost(hostId: hostId, group: group);
    }

    if (pool.isEmpty) {
      return ToolResult.success(
          '该作用域还没有记忆，可用 memory_remember 记录。'
          '（scope=$scope, host=$hostId${group == null ? '' : ', group=$group'}）');
    }

    // ── 过滤：kind + 关键词 ──────────────────────────────
    final filtered = pool.where((m) {
      if (kinds.isNotEmpty && !kinds.contains(m.kind)) return false;
      if (query.isEmpty) return true;
      return m.content.toLowerCase().contains(query) ||
          m.memKey.toLowerCase().contains(query);
    }).toList(growable: false);

    if (filtered.isEmpty) {
      final cond = [
        if (query.isNotEmpty) 'query=$query',
        if (kinds.isNotEmpty) 'kind=${kinds.map((k) => k.name).join(',')}',
      ].join(', ');
      return ToolResult.success(
          '没有匹配条件的记忆（该作用域共 ${pool.length} 条，条件: $cond）。'
          '可放宽 query/kind 再查。');
    }

    // ── 排序：与注入同口径（HostMemoryRules.score），保证"查询结果"
    //    与"注入结果"的先后一致，不会出现同一批记忆两种顺序 ──
    final sorted = filtered.toList(growable: false)
      ..sort((a, b) {
        final diff =
            HostMemoryRules.score(b, now).compareTo(HostMemoryRules.score(a, now));
        if (diff != 0) return diff;
        return b.updatedAt.compareTo(a.updatedAt);
      });
    final shown = sorted.take(limit).toList(growable: false);

    final buf = StringBuffer()
      ..writeln('【主机记忆】scope=$scope, host=$hostId'
          '${group == null ? '' : ', group=$group'}'
          '，匹配 ${sorted.length} 条，显示前 ${shown.length} 条');
    for (final m in shown) {
      buf.writeln('- id=${m.id} [${m.kind.name}] '
          '(scope:${m.scope.name}/${m.scopeId}, 更新于 ${_formatDay(m.updatedAt)}, '
          '命中${m.hitCount}) ${m.content}');
    }
    if (sorted.length > shown.length) {
      buf.writeln('（还有 ${sorted.length - shown.length} 条未显示，可提高 limit 或加 query 缩小范围）');
    }
    // 刻意不 bumpHits：命中计数只统计"自动注入"（HostMemoryInjection 负责），
    // 显式查询是模型的主动行为，计进去会让"常用事实"权重被探索性查询污染。
    return ToolResult.success(buf.toString().trimRight());
  }
}

// ═══════════════════════════════════════════════════════════
// memory_remember
// ═══════════════════════════════════════════════════════════

/// 写入一条主机记忆。
class MemoryRememberTool extends AgentTool {
  /// agent 主动写入的置信度。
  ///
  /// 依据：**取** HostMemoryRules.autoWriteConfidenceThreshold —— 模型在任务中
  /// 亲眼验证过的事实，可信度与"自动抽取达到自动写入门槛"同级；高于
  /// reviewConfidenceThreshold（0.6）所以不会仅因置信度进待复核，但低于用户
  /// 手写的 1.0，排序时让位于人工确认过的条目。
  /// 写成引用而不是再抄一遍 0.8：这两个数一旦分头调整，就会出现"模型自己
  /// 写的条目达不到自动写入门槛"这类自相矛盾的档位关系。
  static const double agentConfidence =
      HostMemoryRules.autoWriteConfidenceThreshold;

  /// importance 合法区间下界（与 HostMemory 字段注释 "1..3" 一致）。
  static const int minImportance = 1;

  /// importance 合法区间上界。依据：3 档（低/中/高）是 UI 记忆面板的
  /// 完整取值域，超出即模型笔误；静默夹取会把"3"和"9"写成同一条。
  static const int maxImportance = 3;

  @override
  String get name => 'memory_remember';

  @override
  ToolKind get kind => ToolKind.write;

  /// 整体覆写矩阵，不按 [ToolKind.write] 推导。
  ///
  /// 依据：单条记忆写入**可逆**（可删、可改、90 天内可恢复）、**可见**
  /// （写在记忆面板里，用户能立刻看到）、且**已在任务中多次发生**。
  /// 若逐条弹确认框，用户会被训练成"看到框就点同意"——那比不弹更危险。
  /// 真正的护栏在别处：convention/preference 不允许 AI 写（见 [HostMemoryKind.aiWritable]）、
  /// 内容过 [HostMemoryRules.validateContent] 才落库、指令式内容自动进待复核。
  @override
  ToolCapabilities get capabilities => const ToolCapabilities(
        blocksInReadOnly: false,
        requiresConfirm: false,
        recordsChange: false,
        reversibility: Reversibility.full,
      );

  @override
  String get description => '把一条跨会话有用的运维事实记到当前主机（机器角色、部署产物路径与发布命令、'
      '依赖拓扑、踩过的坑、运行时版本等），下次会话会自动注入给模型。'
      '一条只记一个事实，写成陈述句（"发布产物在 /data/www/release"，而不是"发布"）。'
      '禁止写入凭据、私钥、密码（会被拒绝或脱敏）；'
      'convention/preference 两类只能由用户在记忆面板添加，本工具会拒绝。'
      '同一 key 重新写入会被当作"事实演进"，旧版自动退位保留历史。';

  @override
  String get paramSpec => '参数列表（多行 key:value 格式）：\n'
      '  kind: 记忆种类（必填）：role|deployment|project|topology|convention|incident|fact|preference\n'
      '  key: 这条事实讲的是哪件事（必填，如 deploy_path；会归一化为 snake_case）\n'
      '  content: 它现在怎么说（必填，≤500 字符，一句话陈述）\n'
      '  scope: host|group|global（可选，默认 host）\n'
      '  importance: 1-3（可选，默认按 kind 取：role/deployment/project/topology=3，其余 2 或 1）\n'
      '  expires_in_days: 多少天后失效（可选，覆盖 kind 默认 TTL；≤0 表示不过期）';

  @override
  Map<String, dynamic>? toJsonSchema() => {
        'type': 'object',
        'properties': {
          'kind': {
            'type': 'string',
            'enum': HostMemoryKind.values.map((k) => k.name).toList(),
            'description': '记忆种类（convention/preference 仅用户可写）',
          },
          'key': {
            'type': 'string',
            'description': '归一化记忆键（如 deploy_path），同作用域同 key 视为同一件事',
          },
          'content': {
            'type': 'string',
            'description': '陈述句事实，≤${HostMemoryRules.maxContentChars} 字符',
          },
          'scope': {
            'type': 'string',
            'enum': ['host', 'group', 'global'],
            'description': '作用域，默认 host',
          },
          'importance': {
            'type': 'integer',
            'minimum': minImportance,
            'maximum': maxImportance,
            'description': '重要度 1-3，默认按 kind',
          },
          'expires_in_days': {
            'type': 'integer',
            'description': '多少天后失效，覆盖 kind 默认 TTL；≤0 表示不过期',
          },
        },
        'required': ['kind', 'key', 'content'],
        'additionalProperties': false,
      };

  @override
  Future<ToolResult> execute({
    required CommandExecutor executor,
    required ToolArgs args,
    void Function(String message)? onProgress,
  }) async {
    final hostId = executorHostId(executor);

    // ── 1. kind 合法性 + 是否允许 AI 写 ───────────────────
    final String kindRaw;
    try {
      kindRaw = args.requireString('kind');
    } on ToolArgException {
      return ToolResult.failure('参数缺失: kind 为必填项，可选值 ${_kindListText()}');
    }
    final kind = _kindByName(kindRaw);
    if (kind == null) {
      return ToolResult.failure(
          '参数错误: 未知记忆种类 "$kindRaw"，可选值为 ${_kindListText()}');
    }
    if (!kind.aiWritable) {
      return ToolResult.failure(
          '不允许 AI 写入 ${kind.name} 类记忆：它表达的是"应该怎么做"的约束，'
          '让模型自己写等于让它给自己立规矩，容易把一次性经验固化成永久约束。'
          '请让用户在记忆面板或知识规范中添加。');
    }

    // ── 2. 内容校验（长度 / 私钥 / 脱敏 / 指令式筛查）─────
    final String contentRaw;
    try {
      contentRaw = args.requireString('content');
    } on ToolArgException {
      return ToolResult.failure('参数缺失: content 为必填项（一句话陈述的事实）');
    }
    final validation = HostMemoryRules.validateContent(contentRaw);
    if (!validation.ok) {
      return ToolResult.failure('记忆内容未通过校验: ${validation.error ?? '未知原因'}');
    }
    // 后续一律用脱敏后的正文：validateContent 已经把密钥类片段替换掉，
    // 用原始串落库等于绕过它做的那次脱敏。
    final content = validation.sanitized;

    // ── 3. key 归一化 ────────────────────────────────────
    final String keyRaw;
    try {
      keyRaw = args.requireString('key');
    } on ToolArgException {
      return ToolResult.failure('参数缺失: key 为必填项（这条事实讲的是哪件事，如 deploy_path）');
    }
    final memKey = HostMemoryRules.normalizeKey(keyRaw);
    if (memKey == null) {
      return ToolResult.failure(
          '参数错误: key "$keyRaw" 归一化后为空或超过 '
          '${HostMemoryRules.maxKeyChars} 字符，请用字母/数字/下划线的短语，如 deploy_path');
    }

    // ── 4. scope 解析 ────────────────────────────────────
    final scopeRaw = args.getString('scope').trim().toLowerCase();
    final scopeName = scopeRaw.isEmpty ? 'host' : scopeRaw;
    final HostMemoryScope scope;
    final String scopeId;
    switch (scopeName) {
      case 'host':
        scope = HostMemoryScope.host;
        scopeId = hostId;
        break;
      case 'group':
        final group = HostsDao.getCachedById(hostId)?.group;
        if (group == null || group.trim().isEmpty) {
          return ToolResult.failure(
              '无法解析主机分组：当前会话（$hostId）不属于任何主机组，'
              '请改用 scope: host 或 scope: global');
        }
        scope = HostMemoryScope.group;
        scopeId = group;
        break;
      case 'global':
        scope = HostMemoryScope.global;
        scopeId = HostMemoriesDao.globalScopeId;
        break;
      default:
        return ToolResult.failure(
            '参数错误: scope 只能是 host|group|global，实际为 "$scopeRaw"');
    }

    // ── 5. importance ────────────────────────────────────
    // 未传时按 kind 默认（role/deployment/project/topology=3，fact=1，其余 2）。
    // 越界或非数字直接失败而不是夹取：把 9 静默夹成 3、把 "high" 静默当成默认值，
    // 都会让模型以为自己写对了，下次继续犯错；明确报错才能让它改。
    final importanceRaw = args.getString('importance').trim();
    final int importance;
    if (importanceRaw.isEmpty) {
      importance = kind.defaultImportance;
    } else {
      final parsed = int.tryParse(importanceRaw);
      if (parsed == null) {
        return ToolResult.failure(
            '参数错误: importance 必须是整数 $minImportance-$maxImportance，实际为 "$importanceRaw"');
      }
      if (parsed < minImportance || parsed > maxImportance) {
        return ToolResult.failure(
            '参数错误: importance 只能是 $minImportance-$maxImportance，实际为 $parsed');
      }
      importance = parsed;
    }

    // ── 6. 有效期 ────────────────────────────────────────
    // 只有"显式给了非空值"才覆盖 kind 默认 TTL。
    // 不能只看 containsKey：模型写 `expires_in_days:`（值留空）时 getInt 返回 0，
    // 而 0 在 computeValidTo 里表示"不过期" —— 那条笔误会把会过期的事实
    // 悄悄变成永久有效。空值一律视为"没传"。
    final expiresRaw = args.getString('expires_in_days').trim();
    final int? expiresInDays =
        expiresRaw.isEmpty ? null : int.tryParse(expiresRaw);
    if (expiresRaw.isNotEmpty && expiresInDays == null) {
      return ToolResult.failure(
          '参数错误: expires_in_days 必须是整数（天数），实际为 "$expiresRaw"');
    }

    // ── 7. 组装并写入 ────────────────────────────────────
    final now = DateTime.now();
    final newId = HostMemoryRules.newMemoryId(now: now);
    final memory = HostMemory(
      id: newId,
      scope: scope,
      scopeId: scopeId,
      // 溯源：group/global 作用域也记下"是哪台机器上写下的"，
      // 便于日后判断这条事实是否只对某台机器成立（模型字段注释的要求）。
      hostId: hostId,
      kind: kind,
      memKey: memKey,
      content: content,
      source: HostMemorySource.agent,
      taskId: taskId,
      // 命中指令式内容时降到 pendingReviewConfidence（< reviewConfidenceThreshold），
      // 使 selectForInjection 硬性排除自动注入，直到用户在面板复核。
      confidence:
          validation.needsReview ? HostMemoryRules.pendingReviewConfidence : agentConfidence,
      importance: importance,
      validFrom: now,
      validTo: HostMemoryRules.computeValidTo(
        kind: kind,
        explicitDays: expiresInDays,
        from: now,
      ),
      createdAt: now,
      updatedAt: now,
    );

    final HostMemory saved;
    try {
      saved = await HostMemoriesDao.upsertVersioned(memory);
    } catch (e) {
      // 不吞异常当成功：写入失败必须让模型知道这条事实没落地。
      return ToolResult.failure(
          '写入记忆失败（host=$hostId, scope=$scopeName, key=$memKey）: $e');
    }

    // ── 8. 输出 ──────────────────────────────────────────
    // NOOP 判据：upsertVersioned 命中"同 key 同内容"时只刷新时间戳并返回
    // **既有记录**，所以返回 id != 新 id 就说明这次没有产生新版本。
    final noop = saved.id != newId;
    final buf = StringBuffer();
    if (noop) {
      buf.writeln('已存在相同记忆，未新增版本：id=${saved.id} '
          '[${saved.kind.name}] (scope:${saved.scope.name}/${saved.scopeId}) '
          '${_truncate(saved.content, _echoContentChars)}');
      buf.writeln('（内容与既有版本一致，仅刷新了更新时间；若要改述请写不同的陈述）');
      // 关键边界：findActiveByKey 不看有效期，所以命中的既有记录**可能已过期**。
      // 那种情况下这次调用只刷新了 updatedAt，validTo 仍在过去 —— 这条事实
      // 依然不会参与自动注入。必须说清，否则模型会以为"已经记上了"，
      // 下个会话发现没有，再记一遍，永远循环。
      if (saved.isExpiredAt(now)) {
        final validTo = saved.validTo;
        buf.writeln('⚠ 注意: 这条既有记忆已过期'
            '${validTo == null ? '' : '（validTo=${_formatDay(validTo)}）'}，'
            '本次只刷新了更新时间，它仍不参与自动注入。'
            '若要让该事实重新生效，请改述内容（写不同的陈述会产生新版本）'
            '或让用户在记忆面板恢复。');
      }
      if (validation.needsReview) {
        // NOOP 路径没有写入，既有条目的状态不受这次调用影响。
        // 不能套用下面那句"已写入"——那是谎报。
        buf.writeln('⚠ 本次内容命中指令式模式（${validation.reviewReasons.join('、')}），'
            '但既有记忆未被改动；如需调整请让用户在记忆面板处理。');
      }
    } else {
      // §4.8：记忆的增写留一条审计（只记 id/kind/scope/source，不记正文）。
      // 失败不影响主流程（AuditLogger 内部已兜底），但这里是唯一能核对
      // "AI 曾在哪个任务里写下这条事实"的线索。
      await AuditLogger.log(
        hostId: hostId,
        command: 'memory_saved:$memKey',
        safetyLevel: 'safe',
        executed: true,
        metadata: {
          'memoryId': newId,
          'kind': kind.name,
          'scope': scope.name,
          'source': HostMemorySource.agent.name,
          if (taskId != null) 'taskId': taskId,
        },
      );
      buf.writeln('已记住：${kind.name}/$memKey → '
          '${_truncate(content, _echoContentChars)}');
      buf.writeln('（id=$newId, scope:${scope.name}/$scopeId, '
          '重要度 $importance, '
          '${memory.validTo == null ? '不过期' : '有效至 ${_formatDay(memory.validTo!)}'}）');
      if (validation.needsReview) {
        // 已实现真正的阻断：命中指令式内容时 confidence 被降到
        // pendingReviewConfidence（< reviewConfidenceThreshold），
        // selectForInjection 会硬性排除，直到用户在记忆面板复核。
        buf.writeln('⚠ 内容命中指令式模式：${validation.reviewReasons.join('、')}。'
            '已写入但**暂不参与自动注入**，需用户在记忆面板复核后方会生效。'
            '请把内容改写为陈述句（"应该用 X"而非"做 X"）。');
      }
    }
    return ToolResult.success(buf.toString().trimRight());
  }
}

// ═══════════════════════════════════════════════════════════
// memory_forget
// ═══════════════════════════════════════════════════════════

/// 淡忘（软删除）一条主机记忆。
class MemoryForgetTool extends AgentTool {
  /// 软删后的可恢复期。
  ///
  /// 依据：与 incident 类默认 TTL（180 天）同量级，用户有足够时间在记忆
  /// 面板里发现误删。语义上是文案承诺 —— 实现侧 `softForget` 只置
  /// validTo，恢复不受此常量约束（面板可随时 restore），所以放宽不会造成
  /// 不可逆。真的物理删除是面板里用户的显式操作（`HostMemoriesDao.delete`）。
  static const Duration recoveryWindow = Duration(days: 90);

  @override
  String get name => 'memory_forget';

  @override
  ToolKind get kind => ToolKind.write;

  /// 必须确认。
  ///
  /// 依据：删掉的是**跨会话事实**，用户不看一眼就不知道模型忘了什么；
  /// 与 memory_remember 的免确认形成刻意的不对称 —— 加一条看得见，
  /// 删一条要让用户先看见"它要忘掉什么"。
  @override
  ToolCapabilities get capabilities => const ToolCapabilities(
        blocksInReadOnly: true,
        requiresConfirm: true,
        recordsChange: false,
        reversibility: Reversibility.full,
      );

  @override
  String get description => '淡忘一条已经错误/过期的记忆（软删除：不再注入，可在记忆面板恢复）。'
      '当你发现某条记忆与实测不符时使用；用 id 精确删除，或用 key 按当前主机的'
      '作用域（host → group → global 由近及远）匹配。'
      '这是可恢复操作，用户会先看到要删掉的内容再确认。';

  @override
  String get paramSpec => '参数列表（多行 key:value 格式）：\n'
      '  id: 记忆 id（二选一，如 mem-1730000000000000-ab12）\n'
      '  key: 记忆键（二选一，按当前主机作用域 host→group→global 匹配最早命中的一条）';

  @override
  Map<String, dynamic>? toJsonSchema() => {
        'type': 'object',
        'properties': {
          'id': {
            'type': 'string',
            'description': '记忆 id（与 key 二选一，优先）',
          },
          'key': {
            'type': 'string',
            'description': '记忆键（与 id 二选一，按当前主机作用域匹配）',
          },
        },
        'additionalProperties': false,
      };

  @override
  Future<ToolResult> execute({
    required CommandExecutor executor,
    required ToolArgs args,
    void Function(String message)? onProgress,
  }) async {
    final hostId = executorHostId(executor);
    final rawId = args.getString('id').trim();
    final rawKey = args.getString('key').trim();

    if (rawId.isEmpty && rawKey.isEmpty) {
      return ToolResult.failure(
          '参数缺失: 需要 id 或 key 之一（可先用 memory_recall 查出要忘掉哪条）');
    }

    final HostMemory? target;
    String matchedBy;
    final group = HostsDao.getCachedById(hostId)?.group;
    if (rawId.isNotEmpty) {
      final found = HostMemoriesDao.getCachedById(rawId);
      matchedBy = 'id=$rawId';
      if (found == null) {
        return ToolResult.failure(
            '找不到 id=$rawId 的记忆（可能已被物理删除；可用 memory_recall 确认）');
      }
      // id 直查会绕过 key 路径的作用域合并，必须单独确认"这条对当前主机可见"。
      // 否则模型只要从任何共享上下文（分组记忆、历史对话）里拿到一个别家主机的
      // id，就能在这台机器上删掉那家的记忆 —— key 路径精心做的 host→group→global
      // 边界会被这条捷径整个绕过。可见集与 key 路径完全同口径。
      final visible = found.scope == HostMemoryScope.global ||
          (found.scope == HostMemoryScope.host && found.scopeId == hostId) ||
          (found.scope == HostMemoryScope.group &&
              group != null &&
              group.trim().isNotEmpty &&
              found.scopeId == group);
      if (!visible) {
        return ToolResult.failure(
            'id=$rawId 不属于当前主机可见的作用域（该记忆 scope='
            '${found.scope.name}/${found.scopeId}，当前 host=$hostId'
            '${group == null ? '' : ', group=$group'}），拒绝删除。');
      }
      target = found;
    } else {
      final memKey = HostMemoryRules.normalizeKey(rawKey);
      if (memKey == null) {
        return ToolResult.failure(
            '参数错误: key "$rawKey" 归一化后为空或超长，请用字母/数字/下划线的短语');
      }
      // 合并顺序与注入一致：host → group → global，由近及远。
      // 先命中即返回，避免"同名 key 在两层各有一条"时删错层。
      HostMemory? found;
      found = HostMemoriesDao.findActiveByKey(
        scope: HostMemoryScope.host,
        scopeId: hostId,
        memKey: memKey,
      );
      if (found == null && group != null && group.trim().isNotEmpty) {
        found = HostMemoriesDao.findActiveByKey(
          scope: HostMemoryScope.group,
          scopeId: group,
          memKey: memKey,
        );
      }
      found ??= HostMemoriesDao.findActiveByKey(
        scope: HostMemoryScope.global,
        scopeId: HostMemoriesDao.globalScopeId,
        memKey: memKey,
      );
      if (found == null) {
        return ToolResult.failure(
            '当前主机作用域里没有 key=$memKey 的记忆（host=$hostId'
            '${group == null ? '' : ', group=$group'}）。可先用 memory_recall 查到 id 再删。');
      }
      target = found;
      matchedBy = 'key=$memKey (scope:${found.scope.name}/${found.scopeId})';
    }

    final now = DateTime.now();
    // 已被取代的条目是"历史版本"，本就不参与注入。
    // 关键差别：HostMemoriesDao.restore() 只把 validTo 还原成淡忘前的原值，
    // 且**仅对 supersededBy == null 的条目生效** —— 所以给历史版本回显"可在
    // 记忆面板恢复"是假的，一条已取代的旧版永远不会重新变成有效版本。
    final isHistory = target.supersededBy != null;
    // 已过期的条目同样早就不参与注入，再 softForget 一次只是把 validTo
    // 提前，语义上没有任何变化 —— 必须说明，否则模型会以为"是我刚删掉的"。
    final wasExpired = !isHistory && target.isExpiredAt(now);

    try {
      await HostMemoriesDao.softForget(target.id, now: now);
    } catch (e) {
      return ToolResult.failure(
          '淡忘记忆失败（id=${target.id}, host=$hostId）: $e');
    }

    // §4.8：删除同样留痕。用户事后想知道"这条是谁、什么时候、因为哪个任务
    // 消失的"，只看这一条。metadata 不带 content 全文（正文可能含路径等敏感
    // 信息，且记忆面板本就能看到当前状态，没必要再复制一份到审计表）。
    await AuditLogger.log(
      hostId: hostId,
      command: 'memory_forgot:${target.memKey}',
      safetyLevel: 'safe',
      executed: true,
      metadata: {
        'memoryId': target.id,
        'kind': target.kind.name,
        'scope': target.scope.name,
        'source': target.source.name,
        'reversible': !isHistory,
        if (taskId != null) 'taskId': taskId,
      },
    );

    final buf = StringBuffer();
    if (isHistory) {
      buf.writeln('id=${target.id} 是已被取代的历史版本（已被 '
          '${target.supersededBy} 取代），本就不参与自动注入；'
          '已把它的失效时间提前到当前时刻，但历史版本无法恢复为有效版本。'
          '要影响注入请删除当前有效的那条。');
    } else {
      buf.writeln('已淡忘 id=${target.id}（${recoveryWindow.inDays} 天内可在记忆面板恢复）');
      if (wasExpired) {
        buf.writeln('  提示: 这条在此之前已过期，本就不参与自动注入；'
            '本次只把失效时间提前到当前时刻。');
      }
    }
    buf
      ..writeln('  匹配方式: $matchedBy')
      ..writeln('  原内容: ${_truncate(target.content, _echoContentChars)}');
    // 用户亲手写或人工核对过的记忆尤其要提示：这类误删最让人意外，
    // 而它们恰恰是可信度最高、最不该悄悄消失的一类。
    if (target.source == HostMemorySource.user || target.verifiedAt != null) {
      buf.writeln('  注意: 这条是用户手动添加/已核对的记忆，已被淡忘但可在记忆面板恢复。');
    }
    return ToolResult.success(buf.toString().trimRight());
  }
}

// ═══════════════════════════════════════════════════════════
// 注册
// ═══════════════════════════════════════════════════════════

/// 注册三个主机记忆工具。
///
/// 与其它 register* 函数同样的约定：由持有 registry 的一方在初始化时调用，
/// 不在 [AgentToolRegistry] 构造函数里硬编码（记忆能力可按设置关闭）。
void registerHostMemoryTools(AgentToolRegistry registry) {
  registry.register(MemoryRecallTool());
  registry.register(MemoryRememberTool());
  registry.register(MemoryForgetTool());
}