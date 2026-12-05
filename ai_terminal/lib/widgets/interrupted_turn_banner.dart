import 'package:flutter/material.dart';

import '../core/constants.dart';
import '../core/theme_colors.dart';
import '../core/ui_text.dart';

/// 历史回合未完成时的横幅：明确标记中断，并提供继续入口
class InterruptedTurnBanner extends StatelessWidget {
  final ThemeColors tc;
  final String? goal;
  final VoidCallback? onContinue;

  /// 中断的具体原因（如"等待确认超时，已自动取消"）
  ///
  /// 有原因时优先显示原因：只说"任务已中断"会让用户以为是点了取消或系统故障，
  /// 而实际上是他离开屏幕 10 分钟 —— 归因错了，下次还会犯。
  final String? reason;

  const InterruptedTurnBanner({
    super.key,
    required this.tc,
    this.goal,
    this.onContinue,
    this.reason,
  });

  @override
  Widget build(BuildContext context) {
    final reasonText = (reason ?? '').trim();
    final goalText = (goal ?? '').trim();
    final subtitle = reasonText.isNotEmpty ? reasonText : goalText;
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: tc.warn.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(rSmall),
        border: Border.all(color: tc.warn.withValues(alpha: 0.25)),
      ),
      child: Row(
        children: [
          Icon(Icons.pause_circle_outline, size: 16, color: tc.warn),
          const SizedBox(width: 7),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  UiText.t('任务已中断', 'Task interrupted'),
                  style: TextStyle(
                    color: tc.warn,
                    fontSize: fSmall,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 1),
                Text(
                  subtitle.isEmpty
                      ? UiText.t('执行记录已保留，可以继续完成',
                          'Execution records were kept — you can pick this up')
                      : subtitle,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: tc.textSub, fontSize: fMicro),
                ),
              ],
            ),
          ),
          if (onContinue != null) ...[
            const SizedBox(width: 8),
            GestureDetector(
              onTap: onContinue,
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                decoration: BoxDecoration(
                  color: tc.brand.withValues(alpha: 0.1),
                  borderRadius: BorderRadius.circular(rXSmall),
                  border: Border.all(color: tc.brand.withValues(alpha: 0.3)),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.play_circle_outline,
                        size: 12, color: tc.brand),
                    const SizedBox(width: 4),
                    Text(
                      UiText.t('继续任务', 'Continue task'),
                      style: TextStyle(
                        color: tc.brand,
                        fontSize: fMicro,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
