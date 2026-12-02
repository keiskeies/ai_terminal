import '../models/agent_event.dart';
import '../models/conversation.dart';
import '../models/operation_report.dart';
import '../models/plan_step.dart';
import '../utils/goal_continuation.dart';

/// 交给压缩模型的一段输入（P1 精简后的会话文本）。
class CompactionInput {
  final String role;
  final String content;
  final String? command;
  final bool? commandSuccess;

  const CompactionInput({
    required this.role,
    required this.content,
    this.command,
    this.commandSuccess,
  });
}

/// 摘要的两个所有权区：`pinned` 由代码维护，`progress` 由模型归并。
class SummarySections {
  final String pinned;
  final String progress;

  const SummarySections(this.pinned, this.progress);
}

/// 把清单裁到条数上限，超限时淘汰**最旧**那条。
///
/// 方向是设计依据里的探针实测出来的：正序遍历 + 「满了就拒不收」留下的是最旧 N 条，
/// 于是第 3 轮的约束记得住、第 9 轮的约束永久丢失——而越新的约束越接近当前动作。
/// 跨轮不丢老事实由 [mergePinned] 的「既有条目先落位」负责，两者各管一段。
void capSummaryLines(Set<String> target, int max) {
  while (target.length > max) {
    target.remove(target.first);
  }
}

/// 把摘要按标记拆回两个区。旧摘要用的是【关键事实】标题，一并识别，
/// 否则历史会话的既有事实会在新格式下整段丢失。
/// 模型对本轮只读区内容的提议标题，与只读区同池合并后不再出现于摘要。
const _proposedFactsHeader = '【新增事实】';

const _pinnedAliases = [
  CompactionFacts.pinnedHeader,
  '【关键事实】',
];

SummarySections splitSummary(String? text) {
  if (text == null || text.trim().isEmpty) {
    return const SummarySections('', '');
  }
  final lines = text.trim().split(RegExp(r'\r?\n'));
  final pinned = <String>[];
  final progress = <String>[];
  var section = progress;
  var inFence = false;

  /// 标题行同行带内容时（`【对话进展】已装 nginx`），内容不能随标题一起丢掉。
  void enter(List<String> target, String remainder) {
    section = target;
    final rest = remainder.trim();
    if (rest.isNotEmpty) section.add(rest);
  }

  for (final rawLine in lines) {
    final trimmed = rawLine.trim();
    if (trimmed.startsWith('```')) {
      inFence = !inFence;
      continue;
    }
    if (!inFence) {
      var handled = false;
      for (final alias in _pinnedAliases) {
        if (!trimmed.startsWith(alias)) continue;
        enter(pinned, trimmed.substring(alias.length));
        handled = true;
        break;
      }
      if (!handled && trimmed.startsWith(CompactionFacts.progressHeader)) {
        enter(progress,
            trimmed.substring(CompactionFacts.progressHeader.length));
        handled = true;
      }
      if (!handled && trimmed.startsWith(_proposedFactsHeader)) {
        // 【新增事实】是模型对本轮只读区内容的提议，与只读区同池去重合并
        enter(pinned,
            trimmed.substring(_proposedFactsHeader.length));
        handled = true;
      }
      if (!handled && trimmed.startsWith('【') && trimmed.contains('】')) {
        // 未知段落标记：按进展处理，避免把无关内容当事实固化
        final end = trimmed.indexOf('】');
        enter(progress, trimmed.substring(end + 1));
        handled = true;
      }
      if (handled) continue;
    }
    if (trimmed.isEmpty) continue;
    section.add(trimmed);
  }
  return SummarySections(
    pinned.join('\n').trim(),
    progress.join('\n').trim(),
  );
}

/// 拼回一份摘要：只读区永远在头部，兜底保头截断时不会被吃掉。
String joinSummarySections(String pinned, String progress) {
  final parts = <String>[
    if (pinned.trim().isNotEmpty) '${CompactionFacts.pinnedHeader}\n$pinned',
    if (progress.trim().isNotEmpty)
      '${CompactionFacts.progressHeader}\n$progress',
  ];
  return parts.join('\n\n').trim();
}

/// 只读区剩余预算小于这个长度时收手：再塞进去的是几十个字符的碎片，既不成句
/// 也挤掉了下一轮能完整放下的事实。
const _minPinnedLineRoom = 24;

/// 本轮新增在只读区预算里的份额下限（1/4）。
///
/// 没有这个下限时，老区一旦占满，本轮新增一行都拿不到预算，而调用方照样把消息
/// 标记 rolledUp——摘要不再增长、原文却不再展开，是静默的信息净损失。
const _pinnedAddedFloorRatio = 0.25;

/// 只读区装不下时按分类标签淘汰的顺序（越靠前越先淘汰）。
///
/// 终态与失败结论在操作单与 events 里独立留存，用户原话与文件变更没有第二处可查。
const _pinnedEvictionTags = ['终态', '失败', '决定', '计划'];

/// 合并两个只读区：按行去重（忽略 `- ` 前缀差异），本轮新增有预算下限。
///
/// 既有条目先占位，所以跨轮已固化的事实总先落位；本轮新增至少拿到 [_pinnedAddedFloorRatio]
/// 的预算，所以老区满了也不会停止吸收。新增实际要不了那么多时，份额让回给老区——
/// 老区不该因为本轮只新增一行就被砍掉大半。裁剪而不是丢弃整行：模型把事实写成
/// 一个超长单行时，丢行等于本轮什么也没留下，调用方会当成压缩失败。
String mergePinned(String existing, String added, int maxChars) {
  final addedCandidates = summaryCandidates(added);
  final addedDemand = _joinedChars(addedCandidates);
  final floor = (maxChars * _pinnedAddedFloorRatio).round();
  final reserved = addedDemand < floor ? addedDemand : floor;
  final out = <String>[
    ..._fitPinnedLines(summaryCandidates(existing),
        maxChars: maxChars, budget: maxChars - reserved, taken: const []),
  ];
  out.addAll(_fitPinnedLines(addedCandidates,
      maxChars: maxChars, budget: maxChars, taken: out));
  return capPinned(out.join('\n'), maxChars);
}

/// 清洗一段只读区：去空行、去标题行、去占位的「无」、区内按行去重，并去掉 `- ` 前缀。
///
/// 进展区与只读区共用这套清洗（都是引号列表），因此进展区 append 也走这里
/// 而不是另写一套解析：两区的去重口径必须一致（D8）。
List<String> summaryCandidates(String source) {
  final out = <String>[];
  final seen = <String>{};
  for (final raw in source.trim().split(RegExp(r'\r?\n'))) {
    final line = raw.trim();
    if (line.isEmpty || line == '无') continue;
    if (_pinnedAliases.any((a) => line == a || line.startsWith(a))) continue;
    final key = line.replaceFirst(RegExp(r'^[-*•]\s*'), '');
    if (key.isEmpty || !seen.add(key)) continue;
    out.add(key);
  }
  return out;
}

/// 把候选行放进 [taken] 之后的空间，返回实际落位的行。
///
/// [budget] 是这一段自己可用的字符数，[maxChars] 是整区上限。
List<String> _fitPinnedLines(List<String> candidates,
    {required int maxChars, required int budget, required List<String> taken}) {
  final seen = taken
      .map((l) => l.replaceFirst(RegExp(r'^[-*•]\s*'), ''))
      .toSet();
  final out = <String>[];
  var used = 0;
  for (final key in candidates) {
    if (!seen.add(key)) continue;
    // 与已落位行之间的换行符按真实占用算，避免整区超预算 1 字符
    final joined = taken.length + out.length == 0 ? 0 : 1;
    final budgetRoom = budget - used - joined;
    final regionRoom = maxChars - _joinedChars([...taken, ...out]) - joined;
    final room = budgetRoom < regionRoom ? budgetRoom : regionRoom;
    if (room < _minPinnedLineRoom) break;
    final kept = clipSummaryHead(key, room);
    used += kept.length + joined;
    out.add(kept);
    if (kept.length < key.length) break;
  }
  return out;
}

/// 若干行按 `\n` 拼接后的字符数（空列表为 0）。
int _joinedChars(List<String> lines) => lines.isEmpty
    ? 0
    : lines.fold<int>(0, (sum, l) => sum + l.length) + lines.length - 1;

/// 只读区超预算时的逐行淘汰：先按标签清掉最可牺牲的行腾位，仍不够才从尾部收手。
/// 原话与变更不在淘汰名单里——它们没有第二处可查。
String capPinned(String text, int maxChars) {
  if (text.length <= maxChars) return text;
  var lines =
      text.split(RegExp(r'\r?\n')).where((l) => l.trim().isNotEmpty).toList();
  for (final tag in _pinnedEvictionTags) {
    if (_joinedChars(lines) <= maxChars) break;
    lines = lines.where((l) => !l.startsWith('[$tag]')).toList();
  }
  if (_joinedChars(lines) <= maxChars) return lines.join('\n');
  // 高价值行本身超预算：从头截会劈开第一行，所以从尾部逐行收手再保头截断
  final kept = <String>[];
  for (final l in lines) {
    if (_joinedChars([...kept, l]) > maxChars) break;
    kept.add(l);
  }
  return clipSummaryHead(kept.join('\n'), maxChars);
}

/// 按 UTF-16 单元保头截断，但不劈开代理对（只读区在头部，保头即保事实）。
String clipSummaryHead(String text, int max) {
  if (max <= 0) return '';
  if (text.length <= max) return text;
  var end = max;
  if (end > 0 &&
      _isHighSurrogate(text.codeUnitAt(end - 1)) &&
      end < text.length &&
      _isLowSurrogate(text.codeUnitAt(end))) {
    end--;
  }
  var out = text.substring(0, end);
  if (out.isNotEmpty && _isHighSurrogate(out.codeUnitAt(out.length - 1))) {
    out = out.substring(0, out.length - 1);
  }
  return out;
}

bool _isHighSurrogate(int unit) => unit >= 0xD800 && unit <= 0xDBFF;

bool _isLowSurrogate(int unit) => unit >= 0xDC00 && unit <= 0xDFFF;

/// 单行/单条长度裁剪：P0 清单每行必须短到值得逐字保留
String _clip(String s, int max) {
  final v = s.trim();
  if (max <= 0) return '';
  if (v.length <= max) return v;
  return '${v.substring(0, max)}…';
}

/// D8：把模型本轮的新进展行 append 到既有进展区后面。
///
/// append 语义下的去重口径与只读区完全一致（[summaryCandidates]）：忽略 `- ` 前缀
/// 差异、去空行与「无」，输出也与其同样不带前缀。与 [mergePinned] 的区别在淘汰
/// 方向：
///
/// - 只读区是「老区合新区」，老条目先落位、标了 [tag] 的条目可被淘汰；
/// - 进展区是「新区合老区」——本轮是追加，新条目必须保留，老区只在超预算时从
///   **最老**那行开始淘汰，因为最老的进展已经不描述当前状态了。
String appendProgress(String existing, String added, int maxChars) {
  final addedLines = summaryCandidates(added);
  if (addedLines.isEmpty) return clipSummaryHead(existing, maxChars);
  final existingLines = summaryCandidates(existing);
  final seen = existingLines.toSet();
  final merged = [...existingLines];
  for (final line in addedLines) {
    if (seen.add(line)) merged.add(line);
  }
  if (merged.isEmpty) return '';
  final joined = merged.join('\n');
  if (joined.length <= maxChars) return joined;
  // 预算装不下：从最新往最老逐个保留，放不下的老行直接淘汰。已选行按加入时
  // 的顺序（最新在前）收集，结束时反转回「最老在前」再拼。
  final keptNewestFirst = <String>[];
  var used = 0;
  for (var i = merged.length - 1; i >= 0; i--) {
    final line = merged[i];
    final addCost = keptNewestFirst.isEmpty ? line.length : 1 + line.length;
    if (used + addCost > maxChars) continue;
    keptNewestFirst.add(line);
    used += addCost;
  }
  if (keptNewestFirst.isEmpty) {
    // 连最新的一行都放不下（本轮新增单行就超预算）：兜底裁最新那行本身
    return clipSummaryHead(merged.last, maxChars);
  }
  return keptNewestFirst.reversed.join('\n');
}

/// 滚动压缩的输入分级（R4：纯函数，不持有引擎状态）。
///
/// 分级落在代码而不是提示词里：P0 由本文件从 typed events 确定性抽取，直接
/// 拼进摘要，模型不合规或摘要兜底截断都吃不掉它们；模型只负责归并 P1。
/// 判据是「AI 下一步需不需要知道」，不是审计留档 —— 命令原文、安全等级、
/// 原始输出、变更记录在 audit_logs / events / change_records 里独立留存。
class CompactionFacts {
  /// 用户原话（短消息整条逐字保留：目标、约束、否决都在里面）
  final List<String> userQuotes;

  /// 破坏性/文件变更 + 回滚命令
  final List<String> changes;

  /// 失败命令与拦截（含退出码、失败类型、错误首行）
  final List<String> failures;

  /// 用户在询问里做过的决定（避免下一轮重问）
  final List<String> decisions;

  /// 任务终态与操作单结论
  final List<String> outcomes;

  /// 计划里未完成/失败的项
  final List<String> planUnfinished;

  /// P1：进模型的精简会话
  final List<CompactionInput> modelInput;

  /// D8 全量重建：不从这里 enc(截断)原文，而交给 [extract] 的 P1 精简，
  /// 但在调用侧允许覆盖窗口。重建时不带本字段，说明没有全量窗口可用（旧练习，
  /// 直接退回 append-only）。
  final List<ConvMessage> rebuildWindow;

  const CompactionFacts({
    this.userQuotes = const [],
    this.changes = const [],
    this.failures = const [],
    this.decisions = const [],
    this.outcomes = const [],
    this.planUnfinished = const [],
    this.modelInput = const [],
    this.rebuildWindow = const [],
  });

  static const String pinnedHeader = '【必须逐字保留】';
  static const String progressHeader = '【对话进展】';

  bool get hasPinned =>
      userQuotes.isNotEmpty ||
      changes.isNotEmpty ||
      failures.isNotEmpty ||
      decisions.isNotEmpty ||
      outcomes.isNotEmpty ||
      planUnfinished.isNotEmpty;

  /// 渲染代码保真段：位于摘要最前，兜底截断保头时不会被吃掉。
  ///
  /// 每条自带分类标签而不是分块标题：只读区会被逐行去重合并成扁平列表，
  /// 分块标题在第二轮合并后会错位，把用户原话挂到「失败」标题下面。
  String renderPinned() {
    final out = StringBuffer()..writeln(pinnedHeader);
    void section(String tag, List<String> items) {
      for (final i in items) {
        out.writeln('- [$tag] $i');
      }
    }

    section('原话', userQuotes);
    section('变更', changes);
    section('失败', failures);
    section('决定', decisions);
    section('计划', planUnfinished);
    section('终态', outcomes);
    return out.toString().trimRight();
  }

  // ── 分级阈值 ──

  /// 短用户消息（含约束、否决、追问）整条保留
  static const int _userVerbatimChars = 300;

  /// 长用户消息只留首尾，中间是粘贴的日志/配置正文
  static const int _userHeadChars = 200;
  static const int _userTailChars = 400;

  /// 短的 assistant 正文整条保留；长的取首尾，中段是分步推理
  static const int _assistantVerbatimChars = 2000;
  static const int _assistantHeadChars = 400;
  static const int _assistantTailChars = 800;

  /// 错误首行长度；审计与 events 里有全文，这里只给 AI 一句可行动的信息
  static const int _errorLineChars = 160;
  static const int _commandClipChars = 120;

  /// 每类 P0 的条数上限：P0 也必须有界，否则自身成为上下文负担
  static const int _maxConstraints = 8;
  static const int _maxChanges = 12;
  static const int _maxFailures = 10;
  static const int _maxDecisions = 8;
  static const int _maxOutcomes = 6;
  static const int _maxPlanItems = 8;

  /// 从待压缩消息里抽取分级结果。消息按会话顺序传入。
  static CompactionFacts extract(List<ConvMessage> messages) {
    final userQuotes = <String>{};
    final changes = <String>{};
    final failures = <String>{};
    final decisions = <String>{};
    final outcomes = <String>{};
    final planUnfinished = <String>{};
    final modelInput = <CompactionInput>[];

    // 计划以最后一次声明为准，早期声明的中间态没有保留价值
    List<PlanStep>? latestPlan;

    for (final m in messages) {
      final events = m.events;
      if (events != null && events.isNotEmpty) {
        final byCommandId = <String, String>{};
        for (final e in events) {
          final cmd = e.command;
          if (e.isCommand && cmd != null && cmd.isNotEmpty) {
            byCommandId[e.id] = cmd;
          }
        }
        for (final e in events) {
          switch (e.type) {
            case AgentEventType.result:
              _classifyResult(e, byCommandId, failures, changes);
              break;
            case AgentEventType.command:
              if (e.blocked == true) {
                _add(failures, _blockedLine(e));
              }
              break;
            case AgentEventType.ask:
              _add(decisions, _askLine(e));
              break;
            case AgentEventType.finish:
              _add(outcomes, _finishLine(e));
              break;
            case AgentEventType.report:
              final r = e.operationReport;
              if (r != null) _classifyReport(r, changes, outcomes);
              break;
            case AgentEventType.plan:
              if (e.planSteps != null && e.planSteps!.isNotEmpty) {
                latestPlan = e.planSteps;
              }
              break;
            case AgentEventType.thought:
            case AgentEventType.text:
            case AgentEventType.info:
              break;
          }
        }
      }

      final content = m.effectiveContent;

      if (m.role == 'user') {
        // 观测消息的内容就是命令输出，P2：结构化摘要已由 result 事件抽取
        if (content.startsWith('观测:')) continue;
        if (_isStatusNoise(content)) continue;
        if (_isGoalContinuation(content)) {
          // 续跑提示词每轮都以 user 落库。整条进池时，模板文字（轮次计数与收尾
          // 约定）会占满原话名额——实测 8/8，第 9 轮的真实约束再也挤不进来。
          // 所以只取目标行：目标每轮相同，按行去重后收敛成一条。
          final objective = _goalContinuationObjective(content);
          if (objective != null) {
            userQuotes.add(_clip(objective, _userVerbatimChars));
          }
        } else {
          var oneLine = _oneLine(content);
          if (oneLine.startsWith(_steeringPrefix)) {
            oneLine = oneLine.substring(_steeringPrefix.length).trim();
          }
          if (oneLine.isNotEmpty && oneLine.length <= _userVerbatimChars) {
            userQuotes.add(oneLine);
          }
        }
        modelInput.add(CompactionInput(
          role: 'user',
          content: _clipMiddle(
              content, _userHeadChars, _userTailChars, _userVerbatimChars),
          command: m.command,
          commandSuccess: m.commandSuccess,
        ));
        continue;
      }

      if (m.role == 'assistant') {
        modelInput.add(CompactionInput(
          role: 'assistant',
          content: _clipMiddle(content, _assistantHeadChars,
              _assistantTailChars, _assistantVerbatimChars),
          command: m.command,
          commandSuccess: m.commandSuccess,
        ));
      }
    }

    if (latestPlan != null) {
      for (final s in latestPlan) {
        if (s.isDone) continue;
        final glyph = s.status == PlanStepStatus.failed ? '失败' : '未完成';
        final note = s.note == null || s.note!.trim().isEmpty
            ? ''
            : '（${_oneLine(s.note!)}）';
        _add(planUnfinished, '$glyph: ${_oneLine(s.title)}$note');
      }
    }

    capSummaryLines(userQuotes, _maxConstraints);
    capSummaryLines(changes, _maxChanges);
    capSummaryLines(failures, _maxFailures);
    capSummaryLines(decisions, _maxDecisions);
    capSummaryLines(outcomes, _maxOutcomes);
    capSummaryLines(planUnfinished, _maxPlanItems);

    return CompactionFacts(
      userQuotes: userQuotes.toList(growable: false),
      changes: changes.toList(growable: false),
      failures: failures.toList(growable: false),
      decisions: decisions.toList(growable: false),
      outcomes: outcomes.toList(growable: false),
      planUnfinished: planUnfinished.toList(growable: false),
      modelInput: modelInput,
    );
  }

  static void _classifyResult(
    AgentEvent e,
    Map<String, String> byCommandId,
    Set<String> failures,
    Set<String> changes,
  ) {
    final cmd = e.command ?? byCommandId[e.commandId ?? ''] ?? '';
    final diff = _diffPart(e);
    if (e.success == false) {
      _add(failures, _failureLine(e, cmd));
    } else if (diff != null) {
      _add(changes,
          '${_clip(cmd.isEmpty ? e.toolName ?? '工具' : cmd, _commandClipChars)} → $diff');
    }
  }

  static void _classifyReport(
    OperationReport r,
    Set<String> changes,
    Set<String> outcomes,
  ) {
    for (final c in r.changes) {
      final parts = <String>[
        _clip(c.command, _commandClipChars),
        if (c.additions != null || c.deletions != null)
          '+${c.additions ?? 0}/-${c.deletions ?? 0}',
        if (c.rollbackCommand != null && c.rollbackCommand!.isNotEmpty)
          '回滚: ${_clip(c.rollbackCommand!, _commandClipChars)}',
        if (c.localRestore) '可本机还原',
        if (!c.success) '未成功',
      ];
      _add(changes, parts.join(' '));
    }
    _add(outcomes, _reportOutcome(r));
  }

  static String _reportOutcome(OperationReport r) {
    final state = switch (r.finishState) {
      'success' => '成功',
      'cancelled' => '已取消',
      'failed' => '失败',
      'interrupted' => '步数上限中断',
      _ => r.finishState,
    };
    final goal = _oneLine(r.goal);
    final conclusion = _oneLine(r.conclusion);
    final cmdStat = '命令 ${r.commandSuccessCount} 成/${r.commandFailureCount} 败';
    final buf = StringBuffer('任务[$state]');
    if (goal.isNotEmpty) buf.write(' 目标: ${_clip(goal, 80)}');
    if (conclusion.isNotEmpty) buf.write(' 结论: ${_clip(conclusion, 200)}');
    buf.write(' $cmdStat');
    if (r.nextActions.isNotEmpty) {
      buf.write(' 建议: ${_clip(_oneLine(r.nextActions.first), 100)}');
    }
    return buf.toString();
  }

  static String? _diffPart(AgentEvent e) {
    if (e.diffAdditions == null && e.diffDeletions == null) return null;
    return '+${e.diffAdditions ?? 0}/-${e.diffDeletions ?? 0}';
  }

  static String _failureLine(AgentEvent e, String cmd) {
    final parts = <String>[
      '命令: ${_clip(cmd.isEmpty ? e.toolName ?? '未知命令' : cmd, _commandClipChars)}',
      if (e.exitCode != null) '退出码 ${e.exitCode}',
      if (e.failureKind != null && e.failureKind!.isNotEmpty) e.failureKind!,
      if (_errorFirstLine(e) != null) _errorFirstLine(e)!,
    ];
    return parts.join(' | ');
  }

  static String _blockedLine(AgentEvent e) {
    final reason = e.permissionDecision == 'reject'
        ? '策略拒绝'
        : e.permissionDecision == 'confirm'
            ? '待确认未执行'
            : '已拦截';
    final risk = e.riskLevel == null || e.riskLevel!.isEmpty
        ? ''
        : '（风险 ${e.riskLevel}）';
    return '拦截: ${_clip(e.command ?? e.toolName ?? '', _commandClipChars)} $reason$risk';
  }

  static String? _askLine(AgentEvent e) {
    final answer = e.chosenAnswer;
    if (answer == null || answer.trim().isEmpty) return null;
    return '问过「${_clip(_oneLine(e.question ?? ''), 80)}」→ 用户选「${_clip(_oneLine(answer), 60)}」';
  }

  static String? _finishLine(AgentEvent e) {
    if (e.type != AgentEventType.finish) return null;
    final summary = _oneLine(e.summary ?? '');
    if (summary.isEmpty) return null;
    return '结束: ${_clip(summary, 200)}';
  }

  static String? _errorFirstLine(AgentEvent e) {
    final raw = e.error != null && e.error!.trim().isNotEmpty
        ? e.error!
        : (e.success == false ? e.outputTail ?? e.output ?? '' : '');
    // 取首行而不是整段单行化：报错的结论在第一行，后面是堆栈与用法提示，
    // 全留下会让每条失败都占满错误预算。
    final line = raw
        .split(RegExp(r'\r?\n'))
        .map((l) => l.trim())
        .firstWhere((l) => l.isNotEmpty, orElse: () => '');
    return line.isEmpty ? null : _clip(line, _errorLineChars);
  }

  /// 运行中补充指令落库时由 provider 加上此前缀，不是用户说的话本身。
  /// 只读区剥掉它：否则同一条约束会以「目标」和「补充」两种写法各占一行，
  /// 逐行去重认不出是同一句话。
  static const String _steeringPrefix = '用户补充:';

  static bool _isStatusNoise(String content) {
    final t = content.trim();
    if (t.isEmpty) return true;
    return t.startsWith('⚠️ 本轮声明了') || t.startsWith('以下 ') || t == '任务已取消';
  }

  static bool _isGoalContinuation(String content) =>
      content.trim().startsWith(kGoalContinuationPrefix);

  /// 从续跑提示词里取回目标本身。取不到就整条不进池：模板文字不是用户说的话。
  static String? _goalContinuationObjective(String content) {
    for (final raw in content.split(RegExp(r'\r?\n'))) {
      final line = raw.trim();
      if (!line.startsWith(kGoalContinuationObjectiveMarker)) continue;
      final objective =
          line.substring(kGoalContinuationObjectiveMarker.length).trim();
      return objective.isEmpty ? null : objective;
    }
    return null;
  }

  /// 单行化：P0 清单每条一行，换行会把摘要结构打散
  static String _oneLine(String text) =>
      text.replaceAll(RegExp(r'\s*\n\s*'), ' ').trim();

  /// 保头尾、丢中段：头部是意图，尾部是结论，中段是过程
  static String _clipMiddle(
      String text, int head, int tail, int verbatimBelow) {
    final trimmed = text.trim();
    if (trimmed.length <= verbatimBelow) return trimmed;
    final dropped = trimmed.length - head - tail;
    if (dropped <= 0) return trimmed;
    return '${trimmed.substring(0, head)}\n…（已精简中段 $dropped 字符）…\n'
        '${trimmed.substring(trimmed.length - tail)}';
  }

  static void _add(Set<String> target, String? value) {
    if (value == null) return;
    final v = value.trim();
    if (v.isEmpty) return;
    target.add(v);
  }

  /// D8：把消息窗口变成一次全量重建的输入（原文窗口从 conv.messages 取，
  /// 仍然走 P1/只读抽取，只是不再 append——压缩了「进展区递归重写」的漂移）。
  ///
  /// [modelInput]（本轮新增的精简）在重建时被忽略，模型只看全量窗口。
  CompactionFacts withRebuildWindow(List<ConvMessage> messages) =>
      CompactionFacts(
        userQuotes: userQuotes,
        changes: changes,
        failures: failures,
        decisions: decisions,
        outcomes: outcomes,
        planUnfinished: planUnfinished,
        modelInput: modelInput,
        rebuildWindow: messages,
      );

  /// 是否处于全量重建模式（D8：进展区达到上限或累计增量周期到了）。
  ///
  /// 只看窗口是否被专门喂入：provider 只有触发重建时才调 [withRebuildWindow]，
  /// 一旦喂入就是重建——即使 [modelInput] 因抽取非空，也不能把窗口当摆设。
  bool get needsRebuild => rebuildWindow.isNotEmpty;

  /// P1 的原生业务输入：重建时把全量窗口（含早期已 rolledUp 的原文）也走一遍
  /// 分级；append 模式只给本轮新增。二者互斥由 [needsRebuild] 保证。
  List<CompactionInput> get effectiveModelInput => needsRebuild
      ? CompactionFacts.extract(rebuildWindow).modelInput
      : modelInput;
}
