import 'package:flutter/material.dart';

/// v4 品牌标识 `s-mark`：圆角方框里一个终端提示符 `>` + 光标横线。
///
/// 设计稿里的 SVG 符号（`viewBox="0 0 24 24"`）：
/// `rect x=2 y=2 w=20 h=20 rx=5` + `path M7.2 8.6 L11 12 l-3.8 3.4 M13 15.4 h4`，
/// 描边 1.75、全圆头圆角。Material 图标里没有同一造型的符号，所以按原几何
/// 用 [CustomPainter] 画，保证缩到 17px 仍和设计稿一致。
///
/// 颜色由外层 `IconTheme`（或 [color]）决定，默认取主题的 `tc.textMain`。
class BrandMark extends StatelessWidget {
  const BrandMark({super.key, this.size = 17, this.color});

  final double size;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final c = color ??
        IconTheme.of(context).color ??
        Theme.of(context).colorScheme.onSurface;
    return SizedBox(
      width: size,
      height: size,
      child: CustomPaint(painter: _BrandMarkPainter(c)),
    );
  }
}

class _BrandMarkPainter extends CustomPainter {
  _BrandMarkPainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final s = size.width / 24.0;
    // 1.75 单位描边按 24 单位视口缩放，最小 1px 以免小尺寸下发虚。
    final stroke = 1.75 * s;
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke < 1.0 ? 1.0 : stroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    // 外框：rect(2,2,20,20) rx=5，内缩半个描边避免被裁掉外沿。
    final inset = stroke / 2;
    final rect = Rect.fromLTWH(
      2 * s + inset - stroke / 2,
      2 * s + inset - stroke / 2,
      20 * s,
      20 * s,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(rect, Radius.circular(5 * s)),
      paint,
    );

    // 提示符 ">"：M7.2 8.6 L11 12 L7.2 15.4
    final chevron = Path()
      ..moveTo(7.2 * s, 8.6 * s)
      ..lineTo(11 * s, 12 * s)
      ..lineTo(7.2 * s, 15.4 * s);
    canvas.drawPath(chevron, paint);

    // 光标横线：M13 15.4 h4
    canvas.drawLine(
      Offset(13 * s, 15.4 * s),
      Offset(17 * s, 15.4 * s),
      paint,
    );
  }

  @override
  bool shouldRepaint(covariant _BrandMarkPainter oldDelegate) =>
      oldDelegate.color != color;
}

/// v4 星形符号 `s-spark`：四角星 `M12 3 l1.9 5.6 L19.5 10.5 l-5.6 1.9
/// L12 18 l-1.9-5.6 L4.5 10.5 l5.6-1.9 z`，描边 1.75、圆角连接。
///
/// 面板头 `.ai-mark` 与空会话引导块用它。不用 `Icons.auto_awesome`：Material
/// 的星是填充多角星（有内凹、大小不同），而且顶栏 AI 开关/记录页/工具时间线
/// 已经在用同一个 Material 图标，页面里多出第二个会让「按图标定位顶栏动作」
/// 的测试与读屏语义产生歧义。
class SparkGlyph extends StatelessWidget {
  const SparkGlyph({super.key, this.size = 13, this.color});

  final double size;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final c = color ??
        IconTheme.of(context).color ??
        Theme.of(context).colorScheme.onSurface;
    return SizedBox(
      width: size,
      height: size,
      child: CustomPaint(painter: _SparkGlyphPainter(c)),
    );
  }
}

class _SparkGlyphPainter extends CustomPainter {
  _SparkGlyphPainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final s = size.width / 24.0;
    final stroke = 1.75 * s;
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke < 1.0 ? 1.0 : stroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final path = Path()
      ..moveTo(12 * s, 3 * s)
      ..lineTo(13.9 * s, 8.6 * s)
      ..lineTo(19.5 * s, 10.5 * s)
      ..lineTo(13.9 * s, 12.4 * s)
      ..lineTo(12 * s, 18 * s)
      ..lineTo(10.1 * s, 12.4 * s)
      ..lineTo(4.5 * s, 10.5 * s)
      ..lineTo(10.1 * s, 8.6 * s)
      ..close();
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(covariant _SparkGlyphPainter oldDelegate) =>
      oldDelegate.color != color;
}
