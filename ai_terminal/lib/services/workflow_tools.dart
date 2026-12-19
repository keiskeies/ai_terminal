import 'dart:math';

import '../core/command_profile.dart';
import '../core/safety_guard.dart';
import '../core/secret_redactor.dart';
import '../models/agent_permission_mode.dart';
import '../models/change_record.dart';
import '../models/runbook.dart';
import '../models/runbook_draft.dart';
import '../models/runbook_schedule.dart';
import '../utils/audit_logger.dart';
import '../utils/tool_args_parser.dart';
import 'agent_logger.dart';
import 'agent_tool.dart';
import 'change_record_service.dart';
import 'change_window_service.dart';
import 'command_executor.dart';
import 'command_runner.dart';
import 'daos.dart';
import 'executor_host.dart';
import 'runbook_scheduler.dart';
import 'tool_capabilities.dart';

// ═══════════════════════════════════════════════════════════
// 工作流（Runbook）与统一台账时间线工具
//
// 五个工具围绕同一件事：把「反复做过的运维操作」变成可复用模板，
// 并让 Agent 能回答"这台机器最近到底发生了什么"。
// ═══════════════════════════════════════════════════════════

/// runbook_propose 的 content 长度上限。
///
/// 依据：内置模板（`lib/core/builtin_runbooks.dart`）最长也就几十行；
/// 超过 8000 字符说明模型把整段日志/整份配置贴进来了 —— 那不是模板，
/// 是待提炼的原始素材。宁可让它先总结，也别把日志灌进 runbooks 表。
const int _kRunbookContentMaxChars = 8000;

/// runbook_run 的命令执行超时（秒）。
///
/// 依据：工作流里常见 apt/yum 安装、前端构建、镜像拉取，60 秒不够用；
/// 但这些又都是有界操作，300 秒足够覆盖绝大多数场景，再长应该走托管作业。
const int _kRunbookRunTimeoutSeconds = 300;

/// 命令输出回填长度上限（保留**尾部**：尾部才是失败现场）。
const int _kOutputTailChars = 2000;

/// 单条台账文本里命令的截断长度（时间线一眼可读即可）。
const int _kTimelineCommandChars = 100;

/// 每个来源一次最多取多少行再按时间窗过滤。
///
/// 依据：三个 DAO 的同步缓存上限在 200~1000 之间，取 200 足以覆盖
/// 常见回看窗口，同时避免把整张表拉进内存做排序。
const int _kTimelineSourceLimit = 200;

/// 保留尾部截断（R8：截断必须留最近的，不是最早的）。
String _tail(String text, int max) {
  if (text.length <= max) return text;
  return '…${text.substring(text.length - max)}';
}

/// 压成单行并截断（台账/摘要用）。
String _oneLine(String text, int max) {
  final one = text.replaceAll(RegExp(r'\s+'), ' ').trim();
  return one.length <= max ? one : '${one.substring(0, max)}…';
}

/// 工作流执行的审计落库，口径与 `execute` / `local_exec` 一致：
/// 执行前 `executed=false`，执行后 `executed=true` + 截断后的结果。
///
/// 截断阈值复用 [CommandRunner.truncateForAudit]（500 字符）—— 审计表是
/// 取证线索，不是输出仓库；模板全文已在 runbooks 表里，不必重复存。
/// 脱敏由 [AuditLogger.log] 统一收口，这里不重复处理。
Future<void> _auditRun({
  required String hostId,
  required String command,
  required SafetyLevel level,
  String? output,
  required bool executed,
  required Map<String, dynamic> metadata,
}) =>
    AuditLogger.log(
      hostId: hostId,
      command: command,
      safetyLevel: level.name,
      output: output == null ? null : CommandRunner.truncateForAudit(output),
      executed: executed,
      metadata: metadata,
    );

String _two(int n) => n.toString().padLeft(2, '0');

/// 请求的 hostId 不是任何已知主机时，给一句"可能问错了机器"的提醒。
///
/// 依据：审计行的 hostId 只可能来自主机表的 id 或本机哨兵 `local`，所以查不
/// 到这个 id 意味着**过滤条件本身落空**，而不等于"那台机器什么都没干"。
/// 不加这句时，一次拼错的 hostId 会得到一条语气完全正常的"最近 24 小时没有
/// 相关操作记录" —— 排查事故时这是最有杀伤力的假阴性：模型会据此断定"没人动
/// 过"，而真实记录在另一台机器上。列出可用 id 是为了让它下一轮能自己改对。
String _unknownHostHint(String hostId) {
  if (hostId == localHostId) return '';
  if (HostsDao.getCachedById(hostId) != null) return '';
  final ids = HostsDao.cached.map((h) => h.id).toList()..sort();
  return '\n注意：$hostId 不是任何已登记主机（也不是 local），以上"没有记录"'
      '可能只是因为查了不存在的机器。可用主机：'
      '${ids.isEmpty ? '（当前没有登记任何主机）' : ids.join('、')}';
}

/// `HH:mm:ss`（审计条目带秒，便于和终端输出去对齐）。
String _clock(DateTime t) => '${_two(t.hour)}:${_two(t.minute)}:${_two(t.second)}';

/// `HH:mm`（变更/工作流条目，秒级差异没有意义）。
String _clockShort(DateTime t) => '${_two(t.hour)}:${_two(t.minute)}';

/// 解析 `variables` 的多行 k=v 文本。
///
/// 只切**第一个** `=`：值里常含 `=`（`url=http://x?a=1`、`opts=-Dx=y`）。
/// 无法解析的行收集为 errors 而不是静默丢弃 —— 少一个变量会让命令带着
/// 字面 `{{var}}` 跑出去。
({Map<String, String> values, List<String> errors}) _parseKeyValueLines(
    String raw) {
  final values = <String, String>{};
  final errors = <String>[];
  for (final line in raw.split('\n')) {
    final text = line.trim();
    if (text.isEmpty) continue;
    final idx = text.indexOf('=');
    if (idx <= 0) {
      errors.add(text);
      continue;
    }
    final key = text.substring(0, idx).trim();
    if (key.isEmpty) {
      errors.add(text);
      continue;
    }
    values[key] = text.substring(idx + 1).trim();
  }
  return (values: values, errors: errors);
}

/// 分类名解析：接受英文枚举名与中文别名（模型在中文语境下会写"巡检"）。
RunbookCategory? _parseCategory(String raw) {
  final value = raw.trim().toLowerCase();
  for (final c in RunbookCategory.values) {
    if (c.name == value) return c;
  }
  const aliases = <String, RunbookCategory>{
    '巡检': RunbookCategory.inspection,
    '安全': RunbookCategory.security,
    '部署': RunbookCategory.deployment,
    '故障排查': RunbookCategory.troubleshooting,
    '排障': RunbookCategory.troubleshooting,
    '日常维护': RunbookCategory.maintenance,
    '维护': RunbookCategory.maintenance,
    '自定义': RunbookCategory.custom,
  };
  return aliases[raw.trim()];
}

/// 合法分类列表（错误提示里回给模型，否则它会反复猜同一个错值）。
String _categoryChoices() => RunbookCategory.values
    .map((c) => '${c.name}（${_categoryLabel(c)}）')
    .join('、');

String _categoryLabel(RunbookCategory c) => switch (c) {
      RunbookCategory.inspection => '巡检',
      RunbookCategory.security => '安全',
      RunbookCategory.deployment => '部署',
      RunbookCategory.troubleshooting => '故障排查',
      RunbookCategory.maintenance => '日常维护',
      RunbookCategory.custom => '自定义',
    };

String _typeLabel(RunbookType t) =>
    t == RunbookType.agent ? 'agent' : 'command';

/// 1. 列出工作流模板（只读）
class RunbookListTool extends AgentTool {
  @override
  String get name => 'runbook_list';

  @override
  ToolKind get kind => ToolKind.read;

  // 只读：放行、不确认、不记账、无变更可回滚（= read 的默认矩阵）
  @override
  ToolCapabilities get capabilities => const ToolCapabilities(
        blocksInReadOnly: false,
        requiresConfirm: false,
        recordsChange: false,
        reversibility: Reversibility.none,
      );

  @override
  String get description =>
      '列出已保存的运维工作流（模板）及其类型/分类/执行次数。'
      '在准备"按已有流程做事"之前先查一遍：用户可能早就沉淀过模板，'
      '重复发明一套流程会让同一件事出现两个口径。';

  @override
  String get paramSpec => '参数列表（多行 key:value 格式）：\n'
      '  category: 分类过滤（可选，inspection|security|deployment|troubleshooting|maintenance|custom）\n'
      '  keyword: 关键词（可选，匹配名称或描述）';

  @override
  Map<String, dynamic>? toJsonSchema() => {
        'type': 'object',
        'properties': {
          'category': {
            'type': 'string',
            'description': '分类过滤（可选）',
            'enum': RunbookCategory.values.map((c) => c.name).toList(),
          },
          'keyword': {
            'type': 'string',
            'description': '关键词，匹配名称或描述（可选）',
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
    final categoryRaw = args.getString('category').trim();
    RunbookCategory? categoryFilter;
    if (categoryRaw.isNotEmpty) {
      categoryFilter = _parseCategory(categoryRaw);
      if (categoryFilter == null) {
        return ToolResult.failure(
            '未知分类: $categoryRaw\n可用分类：${_categoryChoices()}');
      }
    }
    final keyword = args.getString('keyword').trim().toLowerCase();

    final all = RunbooksDao.cached;
    if (all.isEmpty) {
      return ToolResult.success('还没有工作流，可用 runbook_propose 起草。');
    }

    final items = all.where((rb) {
      if (categoryFilter != null && rb.category != categoryFilter) return false;
      if (keyword.isEmpty) return true;
      return rb.name.toLowerCase().contains(keyword) ||
          (rb.description ?? '').toLowerCase().contains(keyword);
    }).toList();

    if (items.isEmpty) {
      return ToolResult.success(
          '没有匹配的工作流（共 ${all.length} 个）。可放宽 category/keyword，'
          '或用 runbook_propose 起草新的模板。');
    }

    // 常用度优先：用户最需要的往往是跑得最多的那条。
    items.sort((a, b) {
      final byCount = b.runCount.compareTo(a.runCount);
      return byCount != 0 ? byCount : a.name.compareTo(b.name);
    });

    final buf = StringBuffer()
      ..writeln('工作流 ${items.length} 个'
          '${categoryFilter == null ? '' : '（分类 ${categoryFilter.name}）'}'
          '${keyword.isEmpty ? '' : '（关键词 $keyword）'}：');
    for (final rb in items) {
      buf.writeln('- id=${rb.id} [${_typeLabel(rb.type)}/${rb.category.name}] '
          '${rb.name}（运行 ${rb.runCount} 次）'
          '${rb.isBuiltin ? ' · 内置' : ''}');
      final desc = (rb.description ?? '').trim();
      if (desc.isNotEmpty) {
        buf.writeln('  ${_oneLine(desc, 120)}');
      }
    }
    return ToolResult.success(buf.toString().trim());
  }
}

/// 2. 起草工作流模板草案（不落库，等用户确认）
class RunbookProposeTool extends AgentTool {
  @override
  String get name => 'runbook_propose';

  @override
  ToolKind get kind => ToolKind.write;

  // 只产出草案：不写 runbooks 表，也不碰目标主机。
  // reversibility 记 full —— 用户确认前没有任何副作用，反悔成本为零。
  @override
  ToolCapabilities get capabilities => const ToolCapabilities(
        blocksInReadOnly: true,
        requiresConfirm: true,
        recordsChange: false,
        reversibility: Reversibility.full,
      );

  /// 不修改目标环境：草案只在本机内存里构造。
  @override
  bool get mutatesTarget => false;

  @override
  String get description =>
      '把刚刚成功做过的一套操作沉淀成可复用的工作流模板【草案】。'
      '本工具不会写库、不会执行任何命令：它只产出草案，由用户点确认后才真正保存。'
      '用法：任务收尾时调用一次，把步骤提炼成 command 型命令或 agent 型自然语言说明。'
      'content 是模板本体（不是本次日志原文），需要留空的位置写 {{变量名}}。';

  @override
  String get paramSpec => '参数列表（多行 key:value 格式）：\n'
      '  name: 模板名称（必填）\n'
      '  category: 分类（必填，inspection|security|deployment|troubleshooting|maintenance|custom）\n'
      '  type: 类型（可选，agent|command，默认 agent）\n'
      '  content: 模板内容（必填；command 型写命令，agent 型写自然语言步骤；变量用 {{var}}）\n'
      '  description: 一句话说明适用场景（可选）';

  @override
  Map<String, dynamic>? toJsonSchema() => {
        'type': 'object',
        'properties': {
          'name': {'type': 'string', 'description': '模板名称'},
          'category': {
            'type': 'string',
            'description': '分类',
            'enum': RunbookCategory.values.map((c) => c.name).toList(),
          },
          'type': {
            'type': 'string',
            'description': '类型（默认 agent）',
            'enum': const ['agent', 'command'],
          },
          'content': {
            'type': 'string',
            'description': '模板内容；变量用 {{var}}',
          },
          'description': {'type': 'string', 'description': '适用场景说明'},
        },
        'required': ['name', 'category', 'content'],
        'additionalProperties': false,
      };

  @override
  Future<ToolResult> execute({
    required CommandExecutor executor,
    required ToolArgs args,
    void Function(String message)? onProgress,
  }) async {
    final String name;
    final String content;
    try {
      name = args.requireString('name');
      content = args.requireString('content');
    } on ToolArgException catch (e) {
      return ToolResult.failure('参数缺失: ${e.key} 为必填项'
          '（name / category / content 三个必填）');
    }

    final categoryRaw = args.getString('category').trim();
    if (categoryRaw.isEmpty) {
      return ToolResult.failure('参数缺失: category 为必填项\n可用分类：${_categoryChoices()}');
    }
    final category = _parseCategory(categoryRaw);
    if (category == null) {
      return ToolResult.failure('未知分类: $categoryRaw\n可用分类：${_categoryChoices()}');
    }

    final typeRaw = args.getString('type').trim().toLowerCase();
    final RunbookType type;
    if (typeRaw.isEmpty || typeRaw == 'agent') {
      type = RunbookType.agent;
    } else if (typeRaw == 'command') {
      type = RunbookType.command;
    } else {
      return ToolResult.failure(
          '未知类型: $typeRaw\n可用类型：agent（AI 执行）、command（直接执行）');
    }

    if (content.length > _kRunbookContentMaxChars) {
      return ToolResult.failure(
          'content 过长（${content.length} 字符 > $_kRunbookContentMaxChars）。'
          '模板应当是可复用的步骤，不是本次的原始日志：请提炼成要点后重新提交'
          '（日志/长输出不需要进模板）。');
    }

    // 私钥整块直接拒绝，而不是脱敏后收下。
    //
    // 与主机记忆同一口径：模板会被反复执行、还会在面板里原样展示给用户，
    // 把 `-----BEGIN …-----` 换成占位符只会得到一条"看起来缺一段"的坏模板
    // —— 用户看不出丢了什么，模型下一轮还可能照原样再交一次。
    // 变量占位符救不了它：`{{$secret}}` 的值由用户每次手输，等于把私钥
    // 当成每次执行的入参，那是设计错误，不是可以补救的写法。
    // 扫描覆盖四个会落库的自由文本字段，不只 content —— 密钥贴进
    // description 同样会长期留在草案表里。
    for (final entry in {
      'name': name,
      'content': content,
      'description': args.getString('description'),
      'rationale': args.getString('rationale'),
    }.entries) {
      if (SecretRedactor.containsKeyMaterial(entry.value)) {
        return ToolResult.failure(
            '${entry.key} 中包含私钥（-----BEGIN … PRIVATE KEY-----，完整块或残片），草案已拒绝。\n'
            '模板不保存私钥内容：主机上已有密钥文件时，模板里引用它的路径即可'
            '（如 `-i ~/.ssh/deploy_key`）；需要用户当场提供密钥的场景请改用连接草案的认证流程。');
      }
    }

    // 变量名必须是合法标识符：runbook 的 {{var}} 会被 resolveContent 按名字替换，
    // 名字里带空格/点号会让变量永远填不进去，执行时才炸。
    final placeholderPattern = RegExp(r'\{\{(.*?)\}\}');
    final badNames = <String>{};
    for (final m in placeholderPattern.allMatches(content)) {
      final varName = m.group(1)!.trim();
      if (!RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$').hasMatch(varName)) {
        badNames.add(m.group(0)!);
      }
    }
    if (badNames.isNotEmpty) {
      return ToolResult.failure(
          '变量名不合法：${badNames.join('、')}\n'
          '变量名只能由字母、数字、下划线组成，且不能以数字开头（如 {{host}}、{{app_dir}}）。');
    }

    final description = args.getString('description').trim();
    final rationale = args.getString('rationale').trim();

    // 落"工作流草案"表，**不**写 runbooks：模型只能起草，用户确认后才进模板库。
    // 与连接草案同构：草案是一个可被 UI 看见、可接受/丢弃的中间态，
    // 而非"只出现在聊天正文里的一段 JSON"（后者用户无法操作，等于没落地）。
    final now = DateTime.now();
    final draft = RunbookDraft(
      id: 'rbdraft-${now.microsecondsSinceEpoch}-${_draftSuffix(now)}',
      name: name,
      // 图标交给用户在确认卡片里改；草案用中性标记。
      icon: '📋',
      type: type,
      category: category,
      content: content,
      description: description.isEmpty ? null : description,
      rationale: rationale,
      sourceTaskId: taskId,
      status: RunbookDraftStatus.pending,
      createdAt: now,
    );

    try {
      await RunbookDraftsDao.upsert(draft);
    } catch (e) {
      // 落草案表失败必须显式报出：用户看不到卡片就会以为"AI 说起草了"，
      // 实际上什么都没有（AGENTS.md R8）。
      return ToolResult.failure('写入工作流草案失败（draftId=${draft.id}）：$e');
    }

    final variables = draft.toRunbook(id: draft.id).getAllVariables();
    final buf = StringBuffer()
      ..writeln('已起草工作流草案「${draft.name}」（尚未保存，等你确认）')
      ..writeln('- 类型：${_typeLabel(draft.type)}'
          '${draft.type == RunbookType.command ? '（变量替换后直接在终端执行）' : '（交给 AI 按步骤执行）'}')
      ..writeln('- 分类：${draft.category.name}（${_categoryLabel(draft.category)}）')
      ..writeln('- 变量：${variables.isEmpty ? '无' : variables.map((v) => '{{$v}}').join('、')}')
      ..writeln('- 内容预览：')
      ..writeln(_oneLine(draft.content, 300))
      ..writeln('已生成工作流草案，请用户在工作流草案面板确认后保存；'
          '确认前不会写入模板库。')
      ..writeln('草案 id: ${draft.id}');
    return ToolResult.success(buf.toString());
  }

  /// 草案 id 后缀：同微秒内多条草案仍可区分（base36 4 位）。
  static String _draftSuffix(DateTime now) =>
      (now.millisecondsSinceEpoch % 1679616).toRadixString(36).padLeft(4, '0');
}

/// 3. 执行 command 型工作流（agent 型不放行，见 description）
class RunbookRunTool extends AgentTool {
  @override
  String get name => 'runbook_run';

  @override
  ToolKind get kind => ToolKind.write;

  /// 命令级判定：本工具内部已按 SafetyGuard 给模板命令定级并做封网期检查
  /// （见 execute 中的 checkCommand）。引擎若按工具级一刀切，封网期里连
  /// `df -h` 这类只读模板也会被拒，与"封网期不许**变更**生产"的语义相反，
  /// 也与 execute 里"只读模板仍可执行"的提示自相矛盾。口径同 local_exec。
  @override
  bool get mutatesTarget => false;

  // 执行模板 = 执行任意命令，可逆性无法预判
  @override
  ToolCapabilities get capabilities => const ToolCapabilities(
        blocksInReadOnly: true,
        requiresConfirm: true,
        recordsChange: false,
        reversibility: Reversibility.unknown,
      );

  @override
  String get description =>
      '在当前会话主机上执行一条已保存的 command 型工作流（模板），变量用 k=v 填充。'
      'agent 型工作流不能用本工具执行 —— 它需要 AI 循环，请让用户在终端的 runbook 面板启动。'
      '当前任务运行中不可嵌套执行（由引擎侧判定，工具内不检测）。'
      '跨主机执行请改用 exec_on。';

  @override
  String get paramSpec => '参数列表（多行 key:value 格式）：\n'
      '  runbookId: 工作流 id（必填，先用 runbook_list 查）\n'
      '  hostId: 目标主机（可选，只能等于当前会话主机；跨机请用 exec_on）\n'
      '  variables: 变量赋值（可选，多行 k=v，如 app_dir=/var/www/app）';

  @override
  Map<String, dynamic>? toJsonSchema() => {
        'type': 'object',
        'properties': {
          'runbookId': {'type': 'string', 'description': '工作流 id'},
          'hostId': {
            'type': 'string',
            'description': '目标主机（仅支持当前会话主机）',
          },
          'variables': {
            'type': 'string',
            'description': '变量赋值，多行 k=v',
          },
        },
        'required': ['runbookId'],
        'additionalProperties': false,
      };

  @override
  Future<ToolResult> execute({
    required CommandExecutor executor,
    required ToolArgs args,
    void Function(String message)? onProgress,
  }) async {
    final String runbookId;
    try {
      runbookId = args.requireString('runbookId');
    } on ToolArgException {
      return ToolResult.failure('参数缺失: runbookId 为必填项（先用 runbook_list 查看可用 id）');
    }

    final currentHost = executorHostId(executor);
    final requestedHost = args.getString('hostId').trim();
    // 'local' 特例在这里自然收敛：本地执行器的 hostId 本来就是 'local'，
    // 两者相等；反过来在 SSH 会话里请求 'local' 必须失败 —— 否则"本地"
    // 工作流会在远端机器上跑。
    if (requestedHost.isNotEmpty && requestedHost != currentHost) {
      return ToolResult.failure(
          'runbook_run 只作用于当前会话主机（$currentHost），请求的主机是 $requestedHost。'
          'runbook_run 只作用于当前会话主机，跨机请用 exec_on。');
    }

    final runbook = RunbooksDao.getCachedById(runbookId);
    if (runbook == null) {
      return ToolResult.failure(
          '找不到工作流 $runbookId；请先用 runbook_list 查看已有 id'
          '（也可能是缓存未加载，稍后重试）。');
    }

    // 产品边界：工具内**不**启动 ReAct 循环。
    // 引擎此刻正在跑一个 ReAct 循环，再嵌套一个会死锁（同一 executor 的
    // 流式输出、确认握手都只有一份）。agent 型工作流由用户从面板启动。
    if (runbook.type == RunbookType.agent) {
      return ToolResult.failure(
          '「${runbook.name}」是 agent 型工作流，需要 AI 循环执行，不能由本工具启动。'
          'agent 型工作流请在终端中用 runbook 面板启动；'
          '工具内请改用 runbook_list 查看后由用户触发。\n'
          '若你只想完成同样的事，可以直接按模板里的步骤继续执行。');
    }

    final parsedVars = _parseKeyValueLines(args.getString('variables'));
    if (parsedVars.errors.isNotEmpty) {
      return ToolResult.failure(
          'variables 有无法解析的行（需要 k=v 形式）：${parsedVars.errors.join(' | ')}');
    }
    final values = parsedVars.values;

    final missing = runbook.unfilledVariables(values);
    if (missing.isNotEmpty) {
      return ToolResult.failure(
          '工作流还有未填变量：${missing.map((v) => '{{$v}}').join('、')}\n'
          '请用 variables 参数按「变量名=值」逐行提供。');
    }

    final command = runbook.resolveContent(values);
    if (command.trim().isEmpty) {
      return ToolResult.failure('工作流「${runbook.name}」的 content 为空，无法执行。');
    }

    // 安全门与命令层同口径：blocked 一律拒绝；warn 级交给引擎的确认流程，
    // 不能因为"命中过任何风险规则"就拒掉正常部署类模板
    // （SafetyGuard.getReason 对 warn 规则也返回文案，直接用会把一半模板拦死）。
    final level = SafetyGuard.check(command);
    final auditMetadata = AuditLogger.commandMetadata(
      command: command,
      permissionMode: permissionMode,
    );
    if (level == SafetyLevel.blocked) {
      final reason = SafetyGuard.getReasonZh(command) ?? SafetyGuard.getTipZh(level);
      await _auditRun(
        hostId: currentHost,
        command: command,
        level: level,
        output: '工作流命令被安全策略拦截: $reason',
        executed: false,
        metadata: auditMetadata,
      );
      return ToolResult.failure('工作流命令被安全策略拦截（blocked）：$reason\n'
          '命令：${_oneLine(command, 200)}');
    }

    // 封网期：与 execute / local_exec / exec_on / 定时任务同一条规则。
    // 这道检查此前只有 runbook 的定时路径有，交互式 runbook_run 完全没有 ——
    // 于是"封网期内不会有变更"只是没走那条路而已，换成执行一条模板就能改主机。
    final (windowAllowed, windowReason) =
        ChangeWindowService.checkCommand(command);
    if (!windowAllowed) {
      await _auditRun(
        hostId: currentHost,
        command: command,
        level: level,
        output: '封网期拦截: ${windowReason ?? ''}',
        executed: false,
        metadata: auditMetadata,
      );
      return ToolResult.failure(
          '封网期拦截：${windowReason ?? '当前不在安全时段内'}\n'
          '工作流模板不会绕过封网期；只读模板（safe 级）仍可执行。');
    }

    // 执行前先落一条 executed=false：崩溃、取消、连接断开时仍能追溯"发起过什么"
    await _auditRun(
      hostId: currentHost,
      command: command,
      level: level,
      executed: false,
      metadata: auditMetadata,
    );

    onProgress?.call('执行工作流「${runbook.name}」…');
    // 这里直接调 executeAndWait，不经过 CommandPreflight 的五道守卫。取舍如下
    // （故意不复述那五道，避免同一规则两处各写一份、日后各自漂移）：
    // - 链式修改拦截：**有意不适用**。把多步固化成一条模板正是 runbook 的存在
    //   理由；每子命令的等级检查仍在下面的 SafetyGuard.check(整条) 里体现，
    //   而且模板要经用户在草案面板确认才存在，不是模型随口拼的。
    // - 语法未闭合：由执行器自己拦（ssh_service / local_terminal_service 都会
    //   产出 unclosedSyntaxConfirmed 诊断），复制一份只会多一处判据。
    // - PS5.1 不支持 `&&`、本机命令误发远程：这两条确实只覆盖了 agent 的
    //   execute 路径。模板作者若是 Windows 本机且写了 `&&`，症状是这次执行
    //   等到超时而不是语法报错 —— 已知缺口，不是漏检：修它需要把 shell 探测
    //   与目标平台判断一起搬进模板执行路径，等模板支持"目标平台"字段时一并做。
    final CommandResult result;
    try {
      result = await executor.executeAndWait(
        command,
        // 300 秒：模板常含安装/构建，60 秒必然误判失败（见常量注释）
        timeout: const Duration(seconds: _kRunbookRunTimeoutSeconds),
        cancelToken: cancelToken,
      );
    } catch (e) {
      // 异常路径没有 CommandResult，判不出命令是否真的进过 shell，
      // 因此仍记 executed=false（与拦截行的口径一致），不写变更台账。
      await _auditRun(
        hostId: currentHost,
        command: command,
        level: level,
        output: '执行中断（取消或连接异常）: $e',
        executed: false,
        metadata: auditMetadata,
      );
      return ToolResult.failure('执行工作流「${runbook.name}」失败：$e\n'
          '命令：${_oneLine(command, 200)}');
    }

    await _auditRun(
      hostId: currentHost,
      command: command,
      level: level,
      output: result.success
          ? (result.stdout.isNotEmpty ? result.stdout : '(无输出)')
          : (result.stderr.isNotEmpty ? result.stderr : '(无错误信息)'),
      executed: true,
      metadata: auditMetadata,
    );
    // 变更台账：口径与引擎的 shell 命令一致 —— safe 级只读不进台账（避免膨胀）。
    // 缺这一条时 risk_explainer 对 runbook_run 的承诺（"执行前的变更会记入
    // 改动台账"）是假的：模板跑完在审计与台账里都查不到，回滚报告也覆盖不到。
    if (level != SafetyLevel.safe) {
      try {
        await ChangeRecordService.record(
          hostId: currentHost,
          command: command,
          success: result.success,
          taskId: taskId,
          // WP3/WP4 证据字段：来源固定为 runbook，目标是整条模板命令剖析出的
          // 受影响路径；CommandResult 的 stdout/stderr/exitCode/duration 原样透传
          source: ChangeRecordSource.runbook,
          targets: CommandAnalyzer.analyze(command).targetPaths,
          exitCode: result.exitCode,
          durationMs: result.duration.inMilliseconds,
          stdout: result.stdout,
          stderr: result.stderr,
        );
      } catch (e) {
        agentLogger.warn('ChangeRecord',
            '记录工作流变更失败(忽略): host=$currentHost, runbook=${runbook.id}, err=$e');
      }
    }

    // 运行次数/最近运行时间是用户判断"哪条模板常用"的唯一依据。
    // 写库失败不能吞掉，但也不该把一次成功的执行报成失败 —— 附在输出里告知。
    String countWarning = '';
    try {
      await RunbooksDao.incrementRunCount(runbook.id);
    } catch (e) {
      countWarning = '\n（注意：运行次数写库失败：$e）';
    }

    final outputTail = _tail(result.stdout, _kOutputTailChars);
    final errTail = _tail(result.stderr, 1000);
    final kindLabel = result.failureKind != CommandFailureKind.none
        ? ' [${result.failureKind.name.toUpperCase()}]'
        : (result.timedOut ? ' [TIMEOUT]' : '');
    final header = '[工作流] ${runbook.name} '
        '(exit=${result.exitCode}, ${result.duration.inMilliseconds}ms)$kindLabel';

    // PTY 模式下 stderr 已并入 stdout，两段都要回传，否则 AI 看不到诊断信息
    final body = <String>[
      header,
      '---',
      outputTail.isEmpty ? '(无输出)' : outputTail,
      if (errTail.isNotEmpty) '--- stderr ---\n$errTail',
      if (result.failureReason != null && result.failureReason!.isNotEmpty)
        'reason: ${result.failureReason}',
    ].join('\n');

    if (result.success) {
      return ToolResult.success('$body$countWarning');
    }
    return ToolResult(
      success: false,
      output: '$body$countWarning',
      error: '工作流「${runbook.name}」命令失败 (exit=${result.exitCode})'
          '${result.failureKind != CommandFailureKind.none ? ' kind=${result.failureKind.name}' : ''}',
    );
  }
}

/// 4. 管理定时执行（create / list / toggle）
class RunbookScheduleTool extends AgentTool {
  @override
  String get name => 'runbook_schedule';

  @override
  ToolKind get kind => ToolKind.write;

  // 定时任务会自己去执行写操作、"恢复"它的含义也只是停用/删除，
  // 已经跑过的副作用收不回来 → partial
  @override
  ToolCapabilities get capabilities => const ToolCapabilities(
        blocksInReadOnly: true,
        requiresConfirm: true,
        recordsChange: false,
        reversibility: Reversibility.partial,
      );

  @override
  String get description =>
      '管理定时工作流：action=create 新建计划，action=list 查看计划，'
      'action=toggle 启用/停用。cron 与 intervalSeconds 二选一。'
      '定时任务无人值守，权限档最高只能到 auto（ask 为默认）：'
      '请求 fullAuto 会被强制降为 ask。';

  @override
  String get paramSpec => '参数列表（多行 key:value 格式）：\n'
      '  action: create|list|toggle（必填）\n'
      '  runbookId: 工作流 id（create 必填）\n'
      '  cron: 5 段 cron，如 "0 3 * * *"（与 intervalSeconds 二选一）\n'
      '  intervalSeconds: 间隔秒数（与 cron 二选一）\n'
      '  hostIds: 目标主机，逗号分隔（可选，默认当前主机）\n'
      '  permissionMode: readOnly|ask|auto（可选，默认 ask；fullAuto 会被降为 ask）\n'
      '  notify: 是否推送通知（可选，默认 true）\n'
      '  catchUp: 错过是否补跑（可选，默认 true）\n'
      '  variables: 变量赋值（可选，多行 k=v）\n'
      '  id: 计划 id（toggle 必填）\n'
      '  enabled: 启用/停用（toggle 必填，true/false）';

  @override
  Map<String, dynamic>? toJsonSchema() => {
        'type': 'object',
        'properties': {
          'action': {
            'type': 'string',
            'enum': const ['create', 'list', 'toggle'],
            'description': '操作类型',
          },
          'runbookId': {'type': 'string', 'description': '工作流 id（create）'},
          'cron': {'type': 'string', 'description': '5 段 cron 表达式'},
          'intervalSeconds': {'type': 'integer', 'description': '间隔秒数'},
          'hostIds': {
            'type': 'string',
            'description': '目标主机，逗号分隔（默认当前主机）',
          },
          'permissionMode': {
            'type': 'string',
            'enum': const ['readOnly', 'ask', 'auto'],
            'description': '定时执行权限档（默认 ask）',
          },
          'notify': {'type': 'boolean', 'description': '是否推送通知（默认 true）'},
          'catchUp': {'type': 'boolean', 'description': '错过是否补跑（默认 true）'},
          'variables': {'type': 'string', 'description': '变量赋值，多行 k=v'},
          'id': {'type': 'string', 'description': '计划 id（toggle）'},
          'enabled': {'type': 'boolean', 'description': '启用/停用（toggle）'},
        },
        'required': ['action'],
        'additionalProperties': false,
      };

  @override
  Future<ToolResult> execute({
    required CommandExecutor executor,
    required ToolArgs args,
    void Function(String message)? onProgress,
  }) async {
    final action = args.getString('action').trim().toLowerCase();
    switch (action) {
      case 'create':
        return _create(executor, args);
      case 'list':
        return _list();
      case 'toggle':
        return _toggle(args);
      case '':
        return ToolResult.failure('参数缺失: action 为必填项（create|list|toggle）');
      default:
        return ToolResult.failure('未知 action: $action（支持 create/list/toggle）');
    }
  }

  /// 定时计划变更留痕（§4.8 口径）。
  ///
  /// 为什么必须留：`runbook_schedules` 表只有 createdAt，没有任何"谁建的、
  /// 什么时候停的"。计划会在无人值守时自己执行命令，事后追查"这条命令哪来
  /// 的"只有两条路 —— 有这条审计，或者承认查不出来。AI 建的计划尤其如此：
  /// 用户当时只是在对话里说了句话，之后完全可能忘记它存在。
  ///
  /// 不记 variables 正文，只记键名：变量的值可能是口令/一次性令牌（这正是
  /// "变量而不是写进模板"的用途），而审计表是明文可读的。键名足以回答
  /// "那次建计划带了哪些参数"。
  ///
  /// 按目标主机逐台落一行，而不是只记第一台：事后是从**某台机器**的时间线
  /// 反查"这条命令哪来的"，只记 hostIds.first 时，多主机的计划在第一台之外
  /// 全都查无此人。默认路径（未指定 hostIds）只有一台，不会放大条数。
  Future<void> _auditSchedule({
    required String tag,
    required RunbookSchedule schedule,
    required String runbookName,
  }) async {
    final hostIds = schedule.hostIds.isEmpty
        ? const [localHostId]
        : schedule.hostIds.toSet().toList(growable: false);
    for (final hostId in hostIds) {
      await AuditLogger.log(
        hostId: hostId,
        command: '$tag:${schedule.runbookId}',
        safetyLevel: SafetyLevel.warn.name,
        executed: true,
        metadata: {
          'scheduleId': schedule.id,
          'runbookId': schedule.runbookId,
          'runbookName': runbookName,
          'frequency': schedule.frequencyLabel,
          'hostIds': schedule.hostIds,
          'permissionMode': schedule.permissionMode.name,
          'enabled': schedule.enabled,
          'variableKeys': schedule.variables.keys.toList(),
        },
      );
    }
  }

  Future<ToolResult> _create(CommandExecutor executor, ToolArgs args) async {
    final String runbookId;
    try {
      runbookId = args.requireString('runbookId');
    } on ToolArgException {
      return ToolResult.failure('参数缺失: runbookId 为必填项（先用 runbook_list 查看可用 id）');
    }
    final runbook = RunbooksDao.getCachedById(runbookId);
    if (runbook == null) {
      return ToolResult.failure(
          '找不到工作流 $runbookId，不能为不存在的工作流建计划（先用 runbook_list 确认 id）。');
    }

    final cron = args.getString('cron').trim();
    final intervalSeconds = args.getInt('intervalSeconds');
    if (cron.isEmpty && intervalSeconds <= 0) {
      return ToolResult.failure(
          '缺少频率：cron 与 intervalSeconds 必须提供一个'
          '（cron 如 "0 3 * * *"；intervalSeconds 如 3600）。');
    }
    if (cron.isNotEmpty && intervalSeconds > 0) {
      return ToolResult.failure(
          '频率冲突：cron 与 intervalSeconds 只能二选一，不能同时提供。');
    }
    if (cron.isNotEmpty) {
      // 复用调度器自己的校验器：能算下次执行时间的表达式才算合法，
      // 否则计划建起来永远不会触发，用户只会以为定时功能坏了。
      final cronError = RunbookScheduler.validateCron(cron);
      if (cronError != null) {
        return ToolResult.failure('cron 表达式不合法：$cronError\n'
            '示例：每 5 分钟 "*/5 * * * *"，每天 3 点 "0 3 * * *"。');
      }
    }

    final hostIdsRaw = args.getStringList('hostIds');
    final hostIds = hostIdsRaw.isEmpty ? <String>[executorHostId(executor)] : hostIdsRaw;

    // 产品硬约束：无人值守的写操作不能由模型放开确认。
    // fullAuto 在这里一律降级为 ask，并把降级结果明确告诉调用方。
    final modeRaw = args.getString('permissionMode').trim();
    var downgraded = false;
    AgentPermissionMode permissionMode;
    if (modeRaw.isEmpty) {
      permissionMode = AgentPermissionMode.ask;
    } else {
      final parsed = parsePermissionMode(modeRaw);
      if (parsed == null) {
        return ToolResult.failure(
            '未知权限档: $modeRaw（可用 readOnly|ask|auto；定时任务不支持 fullAuto）');
      }
      permissionMode = parsed;
    }
    if (permissionMode == AgentPermissionMode.fullAuto) {
      permissionMode = AgentPermissionMode.ask;
      downgraded = true;
    }

    final parsedVars = _parseKeyValueLines(args.getString('variables'));
    if (parsedVars.errors.isNotEmpty) {
      return ToolResult.failure(
          'variables 有无法解析的行（需要 k=v 形式）：${parsedVars.errors.join(' | ')}');
    }

    final now = DateTime.now();
    final schedule = RunbookSchedule(
      // 带上 4 位随机：同一微秒内批量建计划（测试/脚本）时 id 不会撞。
      id: 'sched-${now.microsecondsSinceEpoch}-'
          '${Random().nextInt(10000).toString().padLeft(4, '0')}',
      runbookId: runbookId,
      hostIds: hostIds,
      cron: cron.isEmpty ? null : cron,
      intervalSeconds: cron.isEmpty ? intervalSeconds : null,
      permissionMode: permissionMode,
      enabled: true,
      notify: args.getBool('notify', defaultValue: true),
      catchUp: args.getBool('catchUp', defaultValue: true),
      variables: parsedVars.values,
      // nextRunAt 交给调度器计算：这里算一遍只会算出第二份真相
      nextRunAt: null,
      createdAt: now,
    );

    try {
      await RunbookSchedulesDao.upsert(schedule);
    } catch (e) {
      return ToolResult.failure('保存定时计划失败：$e');
    }
    await _auditSchedule(
        tag: 'runbook_scheduled',
        schedule: schedule,
        runbookName: runbook.name);

    final buf = StringBuffer()
      ..writeln('已创建定时计划 ${schedule.id}')
      ..writeln('- 工作流：${runbook.name}（$runbookId）')
      ..writeln('- 频率：${schedule.frequencyLabel}')
      ..writeln('- 主机：${hostIds.join(', ')}')
      ..writeln('- 权限档：${permissionMode.name}'
          '${permissionMode == AgentPermissionMode.readOnly ? '（只执行只读命令）' : ''}')
      ..writeln('- 通知：${schedule.notify ? '开' : '关'}'
          ' | 错过补跑：${schedule.catchUp ? '开' : '关'}');
    if (downgraded) {
      buf.writeln('注意：定时任务不允许全自动权限，已改为询问档（ask）。'
          '无人值守时写操作会停在"等待审批"，这是有意设计。');
    }
    if (parsedVars.values.isNotEmpty) {
      buf.writeln('- 变量：${parsedVars.values.keys.join(', ')}');
    }
    buf.write('调度器会在下次触发时间自动执行；可用 runbook_schedule(action=list) 查看，'
        'action=toggle 启停。');
    return ToolResult.success(buf.toString());
  }

  ToolResult _list() {
    final all = RunbookSchedulesDao.cached;
    if (all.isEmpty) {
      return ToolResult.success('还没有定时计划。'
          '可用 runbook_schedule(action=create, runbookId=..., cron="0 3 * * *") 新建。');
    }
    final buf = StringBuffer()..writeln('定时计划 ${all.length} 个：');
    for (final s in all) {
      final runbook = RunbooksDao.getCachedById(s.runbookId);
      buf.writeln('- id=${s.id} | runbookId=${s.runbookId}'
          '${runbook == null ? '（工作流已删除）' : '（${runbook.name}）'}'
          ' | ${s.frequencyLabel}'
          ' | 主机 ${s.hostIds.isEmpty ? '(未配置)' : s.hostIds.join(',')}'
          ' | ${s.permissionMode.name}'
          ' | ${s.enabled ? '启用' : '停用'}');
      if (s.nextRunAt != null && s.enabled) {
        buf.writeln('  下次：${s.nextRunAt!.toIso8601String()}');
      }
    }
    return ToolResult.success(buf.toString().trim());
  }

  Future<ToolResult> _toggle(ToolArgs args) async {
    final id = args.getString('id').trim();
    if (id.isEmpty) {
      return ToolResult.failure('参数缺失: id 为必填项（先用 runbook_schedule(action=list) 查）');
    }
    // enabled 必须显式给：默认值会让"忘了写"变成"悄悄启用/停用"。
    if (!args.containsKey('enabled')) {
      return ToolResult.failure('参数缺失: enabled 为必填项（true 启用 / false 停用）');
    }
    final enabled = args.getBool('enabled');
    final schedule = RunbookSchedulesDao.getCachedById(id);
    if (schedule == null) {
      return ToolResult.failure('找不到定时计划 $id（用 action=list 查看现有 id）。');
    }
    try {
      await RunbookSchedulesDao.setEnabled(id, enabled);
    } catch (e) {
      return ToolResult.failure('更新计划 $id 的启用状态失败：$e');
    }
    // 停用与新建一样值得留痕：查"这段时间为什么没人跑"和查"为什么突然跑了"
    // 是同一条线索的两半，而"AI 把某个计划停掉了"这件事必须由用户单方面才能撤销。
    // setEnabled 原地改的就是缓存里这个实例，所以 schedule.enabled 已是切换后的值。
    final runbook = RunbooksDao.getCachedById(schedule.runbookId);
    await _auditSchedule(
      tag: 'runbook_schedule_toggled',
      schedule: schedule,
      runbookName: runbook?.name ?? schedule.runbookId,
    );
    return ToolResult.success('定时计划 $id'
        '${runbook == null ? '' : '（${runbook.name}）'}已${enabled ? '启用' : '停用'}。'
        '${enabled ? '' : '已停用的计划不会再自动执行。'}');
  }
}

/// 5. 统一台账时间线（审计 / 变更 / 工作流执行）
class AuditQueryTool extends AgentTool {
  @override
  String get name => 'audit_query';

  @override
  ToolKind get kind => ToolKind.read;

  // 只读：放行、不确认、不记账、无变更可回滚
  @override
  ToolCapabilities get capabilities => const ToolCapabilities(
        blocksInReadOnly: false,
        requiresConfirm: false,
        recordsChange: false,
        reversibility: Reversibility.none,
      );

  @override
  String get description =>
      '把审计日志、变更台账、定时工作流执行合成一条按时间倒序的统一时间线，'
      '用于回答"这台机器最近发生了什么/为什么变成现在这样"。'
      '排查事故时先看这条时间线，再决定要不要深入某个来源。';

  @override
  String get paramSpec => '参数列表（多行 key:value 格式）：\n'
      '  source: all|audit|change|runbook_run（可选，默认 all）\n'
      '  hours: 回看小时数（可选，默认 24，范围 1~720）\n'
      '  limit: 最大条数（可选，默认 30，范围 1~100）\n'
      '  hostId: 主机 id（可选，默认当前会话主机）\n'
      '  commandContains: 只保留命令含该子串的记录（可选）';

  @override
  Map<String, dynamic>? toJsonSchema() => {
        'type': 'object',
        'properties': {
          'source': {
            'type': 'string',
            'enum': const ['all', 'audit', 'change', 'runbook_run'],
            'description': '数据来源（默认 all）',
          },
          'hours': {
            'type': 'integer',
            'description': '回看小时数（默认 24，1~720）',
          },
          'limit': {'type': 'integer', 'description': '最大条数（默认 30，1~100）'},
          'hostId': {'type': 'string', 'description': '主机 id（默认当前主机）'},
          'commandContains': {'type': 'string', 'description': '命令子串过滤'},
        },
        'additionalProperties': false,
      };

  @override
  Future<ToolResult> execute({
    required CommandExecutor executor,
    required ToolArgs args,
    void Function(String message)? onProgress,
  }) async {
    final sourceRaw = args.getString('source').trim().toLowerCase();
    final source = sourceRaw.isEmpty ? 'all' : sourceRaw;
    const validSources = {'all', 'audit', 'change', 'runbook_run'};
    if (!validSources.contains(source)) {
      return ToolResult.failure(
          '未知 source: $sourceRaw（支持 all|audit|change|runbook_run）');
    }
    // 1..720：1 小时以内看实时排查，720 小时（30 天）覆盖月度回溯；
    // 再长就该导出审计库，而不是让模型读一遍内存缓存。
    final hours = args.getInt('hours', defaultValue: 24).clamp(1, 720);
    final limit = args.getInt('limit', defaultValue: 30).clamp(1, 100);
    final hostId = args.getString('hostId').trim().isEmpty
        ? executorHostId(executor)
        : args.getString('hostId').trim();
    final commandContains = args.getString('commandContains').trim().toLowerCase();
    final cutoff = DateTime.now().subtract(Duration(hours: hours));

    bool matchesCommand(String command) =>
        commandContains.isEmpty || command.toLowerCase().contains(commandContains);

    bool wantAudit = source == 'all' || source == 'audit';
    bool wantChange = source == 'all' || source == 'change';
    bool wantRun = source == 'all' || source == 'runbook_run';

    final entries = <({DateTime time, String line})>[];

    if (wantAudit) {
      // 审计走同步缓存（正序：最早→最新），按时间窗过滤后再倒序合并。
      //
      // 先发后执行会成对写两行（executed=false 发起 / true 完成），所以
      // "未执行"有两种含义：真被拦下，或只是同一次执行的发起行。不加区分地标成
      // "已拦截"，每条成功执行的 warn 命令都会在时间线里凭空多出一条拦截记录 ——
      // 而本工具正是用来回答"这台机器到底被改过什么"的。
      // 判据用 output 是否为空，不按命令文本配对：全仓写审计的六个入口都遵守
      // "发起行不带输出、拦截行必带原因"（agent_engine 明确注释"执行前无输出"，
      // 各拦截分支都填了原因）。按 command 配对会在同一命令跑两次时误判。
      for (final log in AuditLogger.getLogsForHost(hostId,
          limit: _kTimelineSourceLimit)) {
        final rawTime = log['timestamp'];
        final time =
            rawTime is String ? DateTime.tryParse(rawTime) : null;
        if (time == null || time.isBefore(cutoff)) continue;
        final command = (log['command'] as String? ?? '').trim();
        if (!matchesCommand(command)) continue;
        final executed = log['executed'] == true;
        final level = log['safetyLevel'] as String? ?? '';
        final blockedReason = (log['output'] as String?)?.trim();
        final state = executed
            ? '已执行'
            : (blockedReason == null || blockedReason.isEmpty)
                ? '发起'
                : '未执行';
        entries.add((
          time: time,
          line: '[审计] ${_clock(time)} $state'
              '${level.isEmpty ? '' : '($level)'} '
              '${_oneLine(command, _kTimelineCommandChars)}',
        ));
      }
    }

    if (wantChange) {
      final records =
          await ChangeRecordsDao.getByHost(hostId, limit: _kTimelineSourceLimit);
      for (final r in records) {
        if (r.timestamp.isBefore(cutoff)) continue;
        if (!matchesCommand(r.command)) continue;
        final status = r.rolledBack
            ? '已回滚'
            : r.success
                ? '成功'
                : '失败';
        final rollback = r.rollbackCommand == null || r.rollbackCommand!.isEmpty
            ? ''
            : ' → 回滚: ${_oneLine(r.rollbackCommand!, _kTimelineCommandChars)}';
        entries.add((
          time: r.timestamp,
          line: '[变更] ${_clockShort(r.timestamp)} $status '
              '${_oneLine(r.command, _kTimelineCommandChars)}$rollback',
        ));
      }
    }

    if (wantRun) {
      // RunbookRunsDao 只提供"最近 N 条"，没有按 host 查询（表里没有 hostId 列），
      // 因此先取最近的执行记录，再用计划的 hostIds 归属到主机。
      try {
        final runs = await RunbookRunsDao.getRecent(limit: _kTimelineSourceLimit);
        for (final run in runs) {
          final schedule = RunbookSchedulesDao.getCachedById(run.scheduleId);
          // 归属判断：计划还在且明确不含该主机 → 跳过；
          // 计划已删除时保留（无法证伪，宁可多给一条也不要漏掉事故现场）。
          if (schedule != null &&
              schedule.hostIds.isNotEmpty &&
              !schedule.hostIds.contains(hostId)) {
            continue;
          }
          if (run.startedAt.isBefore(cutoff)) continue;
          if (!matchesCommand(run.runbookId)) continue;
          final detail = (run.error ?? run.resultSummary ?? '').trim();
          entries.add((
            time: run.startedAt,
            line: '[工作流] ${_clockShort(run.startedAt)} ${run.statusLabel} '
                '${run.runbookId}'
                '${detail.isEmpty ? '' : ' | ${_oneLine(detail, _kTimelineCommandChars)}'}',
          ));
        }
      } catch (e) {
        return ToolResult.failure('读取工作流执行记录失败（hostId=$hostId）：$e');
      }
    }

    if (entries.isEmpty) {
      return ToolResult.success('最近 $hours 小时 $hostId 没有相关操作记录。'
          '${_unknownHostHint(hostId)}');
    }

    entries.sort((a, b) => b.time.compareTo(a.time));
    final shown = entries.take(limit).toList(growable: false);
    final buf = StringBuffer()
      ..writeln('最近 $hours 小时 $hostId 的操作时间线'
          '（$source，共 ${entries.length} 条，显示 ${shown.length} 条，最新在前）：');
    final hint = _unknownHostHint(hostId);
    if (hint.isNotEmpty) buf.writeln(hint.trim());
    for (final e in shown) {
      buf.writeln('- ${e.line}');
    }
    if (entries.length > shown.length) {
      buf.write('（还有 ${entries.length - shown.length} 条更早的记录，'
          '可加大 limit 或缩小 hours 范围。）');
    }
    return ToolResult.success(buf.toString().trim());
  }
}

/// 注册工作流工具到注册表
void registerWorkflowTools(AgentToolRegistry registry) {
  registry.register(RunbookListTool());
  registry.register(RunbookProposeTool());
  registry.register(RunbookRunTool());
  registry.register(RunbookScheduleTool());
  registry.register(AuditQueryTool());
}