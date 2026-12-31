import 'package:flutter/material.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import '../core/constants.dart';
import '../core/l10n_holder.dart';
import '../core/theme_colors.dart';
import '../core/ui_text.dart';
import '../l10n/app_localizations.dart';
import '../models/chat_session.dart';
import 'logo_widget.dart';

/// v4 `.ubar::before` 左刻度条宽 2px。
const double _kUserTickBarWidth = 2.0;

/// v4 `.ubar::before`：上下各留 3px 再起止刻度。
const double _kUserTickBarInset = 3.0;

/// v4 `.ubar::before`：刻度段长 2px / 间隔 3px（2 3 2 3 余下实线）。
const double _kUserTickDash = 2.0;
const double _kUserTickGap = 3.0;

/// v4 `.ubar` 左内边距 10px。
const double _kUserBarIndent = 10.0;

/// v4 `.ubar .txt{font-size:13.5px;line-height:1.55}`。
const double _kUserTextSize = 13.5;
const double _kUserTextHeight = 1.55;

class MessageBubble extends StatelessWidget {
  final ChatMessage message;
  final bool isStreaming;
  final VoidCallback? onLongPress;

  const MessageBubble({
    super.key,
    required this.message,
    this.isStreaming = false,
    this.onLongPress,
  });

  @override
  Widget build(BuildContext context) {
    final isUser = message.role == 'user';
    final tc = ThemeColors.of(context);

    return Align(
      alignment: isUser ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        constraints: BoxConstraints(
          maxWidth: MediaQuery.sizeOf(context).width * 0.72,
        ),
        margin: EdgeInsets.only(
          bottom: 16,
          left: isUser ? 48 : 0,
          right: isUser ? 0 : 48,
        ),
        child: Column(
          crossAxisAlignment:
              isUser ? CrossAxisAlignment.end : CrossAxisAlignment.start,
          children: [
            // 头像和名称
            if (!isUser)
              Padding(
                padding: const EdgeInsets.only(left: 4, bottom: 6),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const LogoWidget(type: LogoType.mark, size: 16),
                    const SizedBox(width: 6),
                    Text(
                      UiText.t('AI 助手', 'AI Assistant'),
                      style: TextStyle(
                          fontSize: fSmall,
                          color: tc.textSub,
                          fontWeight: FontWeight.w500),
                    ),
                  ],
                ),
              ),

            // 消息内容
            GestureDetector(
              onLongPress: onLongPress,
              child: Container(
                padding: isUser
                    ? const EdgeInsets.only(bottom: 2)
                    : const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                decoration: isUser
                    ? null
                    : BoxDecoration(
                        color: tc.card,
                        borderRadius: const BorderRadius.only(
                          topLeft: Radius.circular(rCard),
                          topRight: Radius.circular(rCard),
                          bottomLeft: Radius.circular(rXSmall),
                          bottomRight: Radius.circular(rCard),
                        ),
                        border: Border.all(color: tc.border),
                      ),
                child: isUser
                    ? _buildUserBar(context, tc)
                    : Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          MarkdownBody(
                            data: message.content,
                            selectable: true,
                            // 规避 flutter_markdown 0.6.23 在 selectable=true 时无条件调用 onSelectionChanged!() 的 bug
                            onSelectionChanged: (_, __, ___) {},
                            styleSheet: MarkdownStyleSheet(
                              p: TextStyle(
                                color: tc.textBody,
                                fontSize: fBody,
                                height: 1.5,
                                fontWeight: FontWeight.w500,
                              ),
                              code: TextStyle(
                                fontFamily: kMonoFontFamily,
                                fontFamilyFallback: kMonoFontFallback,
                                fontSize: fMono,
                                fontWeight: FontWeight.w500,
                                color: tc.textMain,
                                backgroundColor: tc.terminalBg,
                              ),
                              codeblockDecoration: BoxDecoration(
                                color: tc.terminalOutput,
                                borderRadius: BorderRadius.circular(rSmall),
                                border: Border.all(color: tc.border),
                              ),
                              blockquote: TextStyle(color: tc.textSub),
                              blockquoteDecoration: BoxDecoration(
                                border: Border(
                                  left:
                                      BorderSide(color: tc.borderStrong, width: 2),
                                ),
                              ),
                              h1: TextStyle(
                                  color: tc.textMain,
                                  fontSize: fTitle,
                                  fontWeight: FontWeight.bold),
                              h2: TextStyle(
                                  color: tc.textMain,
                                  fontSize: fBody + 2,
                                  fontWeight: FontWeight.bold),
                              h3: TextStyle(
                                  color: tc.textMain,
                                  fontSize: fBody,
                                  fontWeight: FontWeight.w600),
                              listBullet: TextStyle(color: tc.textMain),
                              strong: TextStyle(
                                  color: tc.textMain,
                                  fontWeight: FontWeight.bold),
                              em: TextStyle(
                                  color: tc.textMain,
                                  fontStyle: FontStyle.italic),
                              a: TextStyle(color: tc.run),
                              tableHead: TextStyle(
                                  color: tc.textMain,
                                  fontWeight: FontWeight.bold),
                              tableBody: TextStyle(color: tc.textMain),
                              tableBorder: TableBorder.all(color: tc.border),
                            ),
                          ),
                          // 流式光标指示器
                          if (isStreaming)
                            Container(
                              width: 6,
                              height: 14,
                              margin: const EdgeInsets.only(top: 6),
                              decoration: BoxDecoration(
                                color: tc.run,
                                borderRadius: const BorderRadius.all(
                                    Radius.circular(rXSmall)),
                              ),
                            ),
                        ],
                      ),
              ),
            ),

            // 时间戳
            Padding(
              padding: const EdgeInsets.only(top: 4, left: 4, right: 4),
              child: Text(
                _formatTime(message.timestamp),
                style: TextStyle(
                  fontSize: fMicro,
                  color: tc.textMuted,
                  fontFamily: kMonoFontFamily,
                  fontFamilyFallback: kMonoFontFallback,
                  fontFeatures: kTabularFigures,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// v4 `.ubar`：用户消息去掉整块品牌色气泡，改为左刻度条 + 等宽角色标签 + 正文。
  Widget _buildUserBar(BuildContext context, ThemeColors tc) {
    final l10n = AppLocalizations.of(context) ?? L10n.str;
    final tick = Container(width: _kUserTickBarWidth, color: tc.borderStrong);
    return Stack(
      children: [
        Positioned(
          left: 0,
          top: _kUserTickBarInset,
          bottom: _kUserTickBarInset,
          child: Column(
            children: [
              SizedBox(height: _kUserTickDash, child: tick),
              const SizedBox(height: _kUserTickGap),
              SizedBox(height: _kUserTickDash, child: tick),
              const SizedBox(height: _kUserTickGap),
              Expanded(child: tick),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.only(left: _kUserBarIndent),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                l10n.terminalRoleYou.toUpperCase(),
                style: TextStyle(
                  fontFamily: kMonoFontFamily,
                  fontFamilyFallback: kMonoFontFallback,
                  fontSize: fMini,
                  letterSpacing: fMini * kTrackingCaption,
                  color: tc.textMuted,
                  fontWeight: FontWeight.w600,
                  height: 1.1,
                ),
              ),
              const SizedBox(height: 3),
              SelectableText(
                message.content,
                style: TextStyle(
                  color: tc.textMain,
                  fontSize: _kUserTextSize,
                  height: _kUserTextHeight,
                  fontWeight: FontWeight.w400,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  String _formatTime(DateTime time) {
    return '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}';
  }
}
