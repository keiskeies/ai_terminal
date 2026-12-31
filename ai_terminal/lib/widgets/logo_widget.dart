import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../core/constants.dart';
import '../core/theme_colors.dart';

/// AI Terminal 品牌 LOGO 组件
///
/// 支持三种形态：
/// - [LogoType.mark] 仅图标，适用于顶部栏、空状态
/// - [LogoType.wordmark] 图标 + 文字，适用于启动页、关于页
/// - [LogoType.light] 浅色背景版本
class LogoWidget extends StatelessWidget {
  final LogoType type;
  final double? size;
  final double? iconSize;
  final Color? textColor;

  const LogoWidget({
    super.key,
    this.type = LogoType.mark,
    this.size,
    this.iconSize,
    this.textColor,
  });

  /// 未指定 [size]/[iconSize] 时的默认图标边长。
  static const double kLogoDefaultIconSize = 32;

  /// 字标文字与图标间距（沿用原 10）。
  static const double kLogoWordmarkGap = 10;

  /// 字标字号 = 图标边长 × 0.55（沿用原比例，随图标同缩放）。
  static const double kLogoWordmarkFontRatio = 0.55;

  /// 字标字距：v4 标题级负字距（-0.015em，与 CSS `letter-spacing:-.015em` 同口径）。
  /// 注意是 em 比值，组合时乘字号（见 [kTrackingTitle] 注释）。
  static const double kLogoWordmarkTracking = kTrackingTitle;

  @override
  Widget build(BuildContext context) {
    final isLight = type == LogoType.light;
    final effectiveIconSize = iconSize ?? size ?? kLogoDefaultIconSize;

    if (type == LogoType.wordmark) {
      final tc = ThemeColors.of(context);
      final wordmarkFontSize = effectiveIconSize * kLogoWordmarkFontRatio;
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          SvgPicture.asset(
            'assets/icons/logo_mark.svg',
            width: effectiveIconSize,
            height: effectiveIconSize,
          ),
          const SizedBox(width: kLogoWordmarkGap),
          // 剩余宽度不足时省略字标而不是整行溢出（Row 需要弹性子项才能收缩）。
          Flexible(
            child: Text(
              'AI Terminal',
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: textColor ?? tc.textMain,
                fontSize: wordmarkFontSize,
                fontWeight: FontWeight.w600,
                letterSpacing: wordmarkFontSize * kLogoWordmarkTracking,
              ),
            ),
          ),
        ],
      );
    }

    return SvgPicture.asset(
      isLight
          ? 'assets/icons/logo_mark_light.svg'
          : 'assets/icons/logo_mark.svg',
      width: effectiveIconSize,
      height: effectiveIconSize,
    );
  }
}

enum LogoType { mark, wordmark, light }
