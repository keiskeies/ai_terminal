import '../models/agent_event.dart';

/// 判断一轮历史事件是否是"新格式但未完成"的中断回合
///
/// 旧版本会话没有 report/finish，也没有新格式元数据，不能误标记为中断。
/// 新格式回合至少会带 hostId/toolName/duration/plan 等字段。
bool isInterruptedTurn(List<AgentEvent> events) {
  if (events.isEmpty) return false;
  if (events.any((e) => e.isFinish || e.isReport)) return false;

  final hasNewMetadata = events.any((e) =>
      e.hostId != null ||
      e.toolName != null ||
      e.planSteps != null ||
      e.durationMs != null ||
      e.outputTotalChars != null ||
      e.outputTruncated != null ||
      e.outputTail != null ||
      e.hostResults != null ||
      e.failureKind != null);
  if (!hasNewMetadata) return false;

  return events.any((e) => e.isCommand || e.isPlan || e.isResult);
}

/// 这一轮是否因为"等待确认超时"而中断（§8.2/E-3）
///
/// 与 [isInterruptedTurn] 分开：超时只是中断的一种原因。把它单独判出来，
/// 横幅才能说"超时被取消，可以重新发起"，而不是笼统的"任务已中断" ——
/// 后者会让用户以为是自己点了取消，或者系统出错了。
///
/// 判据是引擎在超时路径上发的那条 notice 事件（`⏱ 确认超时…`）。不按
/// `failureKind` 判：确认超时并没有执行过命令，没有 result 记录可看。
bool hasConfirmTimeoutNotice(List<AgentEvent> events) {
  for (final e in events) {
    // 结构化字段优先：文案会随界面语言变化，字段不会。
    if (e.noticeKind == 'confirm_timeout') return true;
    // 兼容旧数据（本轮之前写入的事件没有 noticeKind）
    final text = e.text;
    if (text == null || text.isEmpty) continue;
    if (text.contains('确认超时')) return true;
    if (text.toLowerCase().contains('confirmation timed out')) return true;
  }
  return false;
}

/// 取该回合最后一次已知主机，用于继续任务时的主机校验
String? lastEventHostId(List<AgentEvent> events) {
  for (var i = events.length - 1; i >= 0; i--) {
    final host = events[i].hostId;
    if (host != null && host.trim().isNotEmpty) return host.trim();
  }
  return null;
}
