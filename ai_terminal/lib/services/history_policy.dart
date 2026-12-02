import '../models/chat_session.dart';
import '../utils/token_estimator.dart';
import 'agent_logger.dart';

/// 对话历史裁剪策略（R4：纯函数，不持有引擎实例状态）。
///
/// 三层策略依次执行：
/// 1. 单条消息截断：超长内容保留尾部，并保证代码块闭合
/// 2. 轮数兜底：保留最近 [maxConversationRounds] 轮，防止 token 估算偏低
/// 3. token-aware：非系统消息 token 超出有效上下文窗口的 [tokenBudgetRatio] 时，
///    从最早的消息开始丢弃，直到降至预算内
///
/// 有效上下文窗口由调用方通过 [contextWindow] 显式传入。
class HistoryPolicy {
  /// 对话历史最大轮数（每轮 = assistant + user）
  static const int maxConversationRounds = 40;

  /// 单条消息最大字符数，超出截断
  static const int maxMessageChars = 4000;

  /// 会话压缩触发比例：上下文占用达到窗口的这一比例时触发滚动压缩。
  static const double compactionTokenRatio = 0.8;

  /// token-aware 裁剪预算比例（保险丝）。
  ///
  /// 必须高于压缩触发线：压缩是正常路径，会先跑并留下摘要；这一层只在压缩之后
  /// 仍超窗口时兜底。抢跑会把消息在摘要形成之前就静默丢掉（既无 rolledUp 标记
  /// 也无摘要）。这个顺序由 compaction_facts_test 的阈值顺序用例守住。
  static const double tokenBudgetRatio = 0.9;

  /// 压缩净收益下限（占上下文窗口的比例）。
  ///
  /// 一次压缩至少要腾出窗口这么多才算值得：压缩本身要花一次模型调用，收益低于这
  /// 条线就是「花了钱但下一步马上又满」。对齐 Claude Code `clear_at_least` 的口径。
  static const double compactionMinBenefitRatio = 0.10;

  /// 压缩迟滞带（占窗口的比例）：距上次压缩后的占用不足这个幅度时不再压。
  ///
  /// 没有这一条，20 轮阈值会在压缩后立刻再次命中（阈值按未压缩轮数算），形成
  /// 「压完马上又压」的抖动，每下都白付一次模型调用。
  ///
  /// 必须明显高于 [compactionMinBenefitRatio]：净收益门控已经把「腾不出这么多」的
  /// 那一批挡掉了，迟滞带要是等于下限就永远命中不了（能过门控的增量必然 ≥ 下限），
  /// 成了死代码。取 2× 下限，专门管另一种情形——占用还在涨但还早，别一次压完马上
  /// 又压第二次。
  static const double compactionCooldownRatio = 0.20;

  /// 观测消息专用上限：失败观测头 2000+尾 6000 必须完整进模型，
  /// 通用 4000 上限会把分级截断保留的报错头部再次砍掉（O2）
  static const int maxObservationMessageChars = 12000;

  /// 原地裁剪 [messages]：先截断长消息，再轮数兜底，最后 token-aware 裁剪。
  /// 预算比例见 [tokenBudgetRatio]，留出剩余窗口给 system prompt + 当前 user
  /// prompt + completion。
  ///
  /// 返回第 3 层**丢弃**的非系统消息条数。这一层是保险丝：被它丢掉的消息既没有
  /// rolledUp 标记也没有进摘要，是真正的上下文丢失。调用方需要把它显式告知用户，
  /// 所以这里必须把数字带出去，而不是只留一行没人看的日志。
  static int trimMessages(
    List<ChatMessage> messages, {
    required int contextWindow,
  }) {
    // 保留 system 消息
    final systemMsgs = messages.where((m) => m.role == 'system').toList();
    final nonSystemMsgs = messages.where((m) => m.role != 'system').toList();

    // 第 1 层：单条消息截断（先截断再做 token 估算，避免单条消息撑爆预算）
    final truncated = <ChatMessage>[];
    for (final msg in nonSystemMsgs) {
      final cap = msg.content.startsWith('观测:')
          ? maxObservationMessageChars
          : maxMessageChars;
      if (msg.content.length > cap) {
        var t = msg.content.substring(msg.content.length - cap);
        // 确保代码块完整闭合：统计 ``` 数量，奇数则补一个 ```
        final openCount = '```'.allMatches(t).length;
        if (openCount % 2 != 0) {
          t = '$t\n```';
        }
        truncated.add(ChatMessage.create(
          role: msg.role,
          content: '...(已截断前 ${msg.content.length - cap} 字符)\n$t',
        ));
      } else {
        truncated.add(msg);
      }
    }

    // 第 2 层：轮数兜底裁剪
    const maxNonSystem = maxConversationRounds * 2;
    var kept = truncated.length > maxNonSystem
        ? truncated.skip(truncated.length - maxNonSystem).toList()
        : truncated;
    if (kept.length != truncated.length) {
      agentLogger.info(
          'TrimMsgs', '轮数裁剪: ${truncated.length} → ${kept.length} 条');
    }

    // 第 3 层：token-aware 裁剪（保留最近消息，丢弃最早的）
    final tokenBudget = (contextWindow * tokenBudgetRatio).round();
    var totalTokens = TokenEstimator.estimateHistory(kept);
    var droppedCount = 0;
    if (totalTokens > tokenBudget) {
      final originalCount = kept.length;
      // 从最早开始丢弃，直到总 token 数降至预算以下或仅剩 2 条。
      // 先算删除下标再 sublist，避免循环 removeAt(0) 的 O(n²) 移动。
      var drop = 0;
      while (drop < kept.length - 2 && totalTokens > tokenBudget) {
        totalTokens -= TokenEstimator.estimateMessage(kept[drop]);
        drop++;
      }
      if (drop > 0) kept = kept.sublist(drop);
      droppedCount = drop;
      agentLogger.warn(
        'TrimMsgs',
        'token-aware 裁剪: $originalCount → ${kept.length} 条, '
            'tokens=$totalTokens/$tokenBudget (ctx=$contextWindow)',
      );
    }

    messages
      ..clear()
      ..addAll(systemMsgs)
      ..addAll(kept);
    return droppedCount;
  }
}
