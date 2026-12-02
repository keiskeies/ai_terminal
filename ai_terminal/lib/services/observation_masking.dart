import '../models/chat_session.dart';
import 'agent_logger.dart';

/// 旧观测正文的 masking（工具结果清理）。
///
/// 中段上下文压力几乎全来自观测：单条上限 `HistoryPolicy.maxObservationMessageChars`
/// = 12000 字符，一个 30 步任务就能把窗口吃掉大半，而其中真正影响下一步决策的只有
/// 「哪条命令、成没成、退出码、输出首行」。正文换成一行句柄是零模型成本的压缩。
///
/// 只作用于引擎的活历史：观测消息不落库（`conv.messages` 里没有 `观测:` 开头的消息），
/// 所以这一层与 store 侧的滚动压缩是两条独立通道，各自算各自的收益，别把这里的
/// 节省算进压缩净收益门控。
class ObservationMasking {
  ObservationMasking._();

  /// 最近 K 条观测保持完整：AI 正在据此行动的那条绝不能动，上一条也常要回看。
  static const int keepRecent = 3;

  /// 短于这个长度的观测不值得清理：省下的是几十上百字符，代价是多一行句柄。
  static const int minMaskableChars = 600;

  /// 句柄整行长度上限（按 rune 截断）。
  static const int _handleMaxChars = 320;

  /// 观测消息的公共前缀。清理后的句柄仍以它开头，所有按前缀识别观测的地方
  /// （HistoryPolicy 的专用上限、压缩事实的跳过）才会继续把它当观测而不是
  /// 当成用户原话。
  static const String prefix = '观测: ';

  static const String _handledPrefix = '观测: (已清理) ';

  /// 原地把超出最近 [keepRecent] 条的成功观测正文换成一行句柄。
  ///
  /// 失败观测**不处理**：失败现场是我们已知的最高价值数据（AI 据此换命令），而且
  /// 失败往往连着出现，清掉第一条正是它下一步要引用的那条。
  static ObservationMaskingResult mask(List<ChatMessage> messages) {
    final indices = <int>[];
    for (var i = 0; i < messages.length; i++) {
      final m = messages[i];
      if (m.role != 'user') continue;
      if (!m.content.startsWith(prefix)) continue;
      indices.add(i);
    }
    var masked = 0;
    var charsFreed = 0;
    if (indices.length <= keepRecent) {
      return const ObservationMaskingResult(masked: 0, charsFreed: 0);
    }
    for (final i in indices.take(indices.length - keepRecent)) {
      final m = messages[i];
      final handle = _handleOf(m.content);
      if (handle == null) continue;
      if (handle.length >= m.content.length) continue;
      charsFreed += m.content.length - handle.length;
      messages[i] = ChatMessage.create(role: 'user', content: handle);
      masked++;
    }
    if (masked > 0) {
      agentLogger.info('Compact',
          '观测清理: $masked 条旧观测正文换成句柄，省出 $charsFreed 字符');
    }
    return ObservationMaskingResult(masked: masked, charsFreed: charsFreed);
  }

  /// 从观测正文解析出一行句柄。识别不了的格式一律返回 null，即保持原文不动。
  static String? _handleOf(String content) {
    if (content.startsWith(_handledPrefix)) return null;
    if (content.length < minMaskableChars) return null;
    final head = content.split(RegExp(r'\r?\n')).first.trim();
    // 标题形如「观测: 命令 `x` 执行成功」/「观测: 命令 `x` 执行失败 (退出码: 1)」
    if (!head.startsWith(prefix)) return null;
    // 多行命令（工具调用的多行参数）不处理：命令原文塞不进一行句柄，
    // 清了等于让 AI 失去唯一线索。
    if (!head.endsWith('执行成功') && !head.contains('执行失败')) return null;
    // 失败现场保留全文（见 mask 的说明）
    if (head.contains('执行失败')) return null;
    final nl = content.indexOf('\n');
    final rest = nl < 0 ? '' : content.substring(nl + 1);
    final body = _outputBody(rest);
    final buf = StringBuffer(_handledPrefix)
      ..write(head.substring(prefix.length));
    if (body != null && body.isNotEmpty) {
      buf.write(' | 输出 ${body.length} 字符已省略');
      final firstLine = _firstNonEmptyLine(body);
      if (firstLine != null) buf.write(' | 首行: $firstLine');
    }
    // 整行裁剪，绝不劈开 emoji 或反引号包裹的命令
    return clipToRunes(buf.toString(), maxChars: _handleMaxChars);
  }

  /// 「输出:」段的正文；没有该段时返回 null（不把标题之外的杂项当输出计数）。
  static String? _outputBody(String rest) {
    final m = RegExp(r'输出:[ \t]*\r?\n').firstMatch(rest);
    return m == null ? null : rest.substring(m.end);
  }

  static String? _firstNonEmptyLine(String body) {
    for (final raw in body.split(RegExp(r'\r?\n'))) {
      final line = raw.trim();
      if (line.isNotEmpty) return line;
    }
    return null;
  }

  /// 供测试与诊断：判断一条消息是否是已清理的句柄。
  static bool isHandled(String content) => content.startsWith(_handledPrefix);
}

/// 一次 masking 的产出：清理条数与省出的字符数。
///
/// 两个数都要给调用方：条数决定要不要提示用户，字符数是唯一能换算成
/// 上下文压力的量（观测不落库，所以不能从摘要长度反推）。
class ObservationMaskingResult {
  final int masked;
  final int charsFreed;

  const ObservationMaskingResult({
    required this.masked,
    required this.charsFreed,
  });

  bool get changed => masked > 0;
}

/// 按 rune 截断并补省略号（避免劈开 emoji）。与 Conversation.clampToRunes 同语义，
/// 这里内联一份是为了不把 services 层耦合到 models 层的会话类。
String clipToRunes(String text, {required int maxChars}) {
  final runes = text.runes.toList(growable: false);
  if (runes.length <= maxChars) return text;
  return '${String.fromCharCodes(runes.take(maxChars))}…';
}
