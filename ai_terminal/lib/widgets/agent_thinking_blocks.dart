import 'package:flutter/material.dart';

import '../core/constants.dart';
import '../core/theme_colors.dart';
import '../core/ui_text.dart';
import '../utils/live_thought_text.dart';

/// v4 `.think{border-left:2px solid line}`。
const double _kThinkRuleWidth = 2.0;

/// v4 `.think{font-size:12.5px;line-height:1.6}`。
const double _kThinkTextSize = 12.5;
const double _kThinkTextHeight = 1.6;

/// 模型原生推理块（reasoning_content / reasoning）。
///
/// 只有部分网关返回该字段；这不是 ReAct 的「思考:」，而是模型自己的推理流。
/// 限高避免长推理把正文挤走，任务结束即从状态里清掉。
class ModelReasoningBlock extends StatelessWidget {
  const ModelReasoningBlock({
    super.key,
    required this.text,
    required this.tc,
  });

  final String text;
  final ThemeColors tc;

  @override
  Widget build(BuildContext context) {
    // v4 `.think`：左 2px line 竖线 + mono 小标 + 12.5/1.6 正文，不再用带框卡片。
    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.fromLTRB(10, 1, 0, 2),
      decoration: BoxDecoration(
        border: Border(
          left: BorderSide(color: tc.border, width: _kThinkRuleWidth),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.psychology_outlined, size: 12, color: tc.textMuted),
              const SizedBox(width: 4),
              Text(
                UiText.t('模型思考', 'Model thinking'),
                style: TextStyle(
                  fontFamily: kMonoFontFamily,
                  fontFamilyFallback: kMonoFontFallback,
                  fontSize: fMini,
                  letterSpacing: fMini * kTrackingCaption,
                  color: tc.textMuted,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
          const SizedBox(height: 3),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 160),
            child: SingleChildScrollView(
              primary: false,
              child: Text(
                text,
                style: TextStyle(
                  color: tc.textSub,
                  fontSize: _kThinkTextSize,
                  height: _kThinkTextHeight,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 流式过程中的当前步「思考中」块。
///
/// ReAct 原文里混着 思考/动作/命令/选项 等协议行，展示前先剥掉协议，
/// 只把正在生成的思考正文逐字显示出来；步骤结束由结构化事件接管。
class LiveThoughtBlock extends StatelessWidget {
  const LiveThoughtBlock({
    super.key,
    required this.rawText,
    required this.tc,
  });

  final String rawText;
  final ThemeColors tc;

  @override
  Widget build(BuildContext context) {
    final text = extractLiveThought(rawText);
    if (text.isEmpty) return const SizedBox.shrink();
    // v4 `.think`：流式思考同上，竖线 + mono 小标，标题用 run 表示正在进行。
    return Container(
      margin: const EdgeInsets.only(top: 2, bottom: 4),
      padding: const EdgeInsets.fromLTRB(10, 1, 0, 2),
      decoration: BoxDecoration(
        border: Border(
          left: BorderSide(color: tc.border, width: _kThinkRuleWidth),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              // 静态图标而不是 CircularProgressIndicator：流式可能持续几十秒，
              // 常驻 spinner 会以满帧率持续调度重绘，把整机的 GPU 占用拉高
              Icon(Icons.psychology_outlined, size: 11, color: tc.run),
              const SizedBox(width: 5),
              Text(
                UiText.t('思考中', 'Thinking'),
                style: TextStyle(
                  fontFamily: kMonoFontFamily,
                  fontFamilyFallback: kMonoFontFallback,
                  fontSize: fMini,
                  letterSpacing: fMini * kTrackingCaption,
                  color: tc.textMuted,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
          const SizedBox(height: 3),
          Text(
            text,
            style: TextStyle(
              color: tc.textBody,
              fontSize: _kThinkTextSize,
              height: _kThinkTextHeight,
            ),
          ),
        ],
      ),
    );
  }
}
