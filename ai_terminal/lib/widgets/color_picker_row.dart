import 'package:flutter/material.dart';
import '../core/constants.dart';
import '../core/theme_colors.dart';
import '../core/ui_text.dart';

/// 标签颜色选择：v3 色板 + 选中态外圈环（色环 + 深色对勾），首位提供「无颜色」。
/// v4 仪表语言：色块与色环均为 2px 圆角方块（工业色卡语言，不再用圆点）。
class ColorPickerRow extends StatelessWidget {
  final String? selectedColor;
  final ValueChanged<String?> onColorSelected;

  const ColorPickerRow({
    super.key,
    this.selectedColor,
    required this.onColorSelected,
  });

  /// 色块边长（沿用 20，与设置抽屉原有视觉尺寸一致）。
  static const double kSwatchSize = 20;
  /// 选中/悬停色环外框（色块 20 + 2×2px 环 + 2px 呼吸间隙）。
  static const double kSwatchRingSize = 28;
  /// 色环线宽，与 v4 焦点环/选中条同口径。
  static const double kSwatchRingWidth = 2;
  /// 色块圆角，走 v4 最小圆角档。
  static const double kSwatchRadius = rXSmall;

  Color? get _selectedColor {
    if (selectedColor == null) return null;
    return Color(int.parse(selectedColor!.replaceFirst('#', '0xFF')));
  }

  String _colorToHex(Color color) {
    return '#${color.toARGB32().toRadixString(16).substring(2).toUpperCase()}';
  }

  @override
  Widget build(BuildContext context) {
    final tc = ThemeColors.of(context);
    return Wrap(
      spacing: 10,
      runSpacing: 10,
      children: [
        _Swatch(
          selected: selectedColor == null,
          onTap: () => onColorSelected(null),
          ringColor: tc.textSub,
          tooltip: UiText.t('无颜色', 'No color'),
          child: Container(
            width: ColorPickerRow.kSwatchSize,
            height: ColorPickerRow.kSwatchSize,
            decoration: BoxDecoration(
              color: tc.surface,
              borderRadius: BorderRadius.circular(ColorPickerRow.kSwatchRadius),
              border: Border.all(color: tc.border),
            ),
            child: Icon(Icons.block, size: 12, color: tc.textMuted),
          ),
        ),
        for (final color in tagColors)
          _Swatch(
            selected: _selectedColor == color,
            onTap: () => onColorSelected(_colorToHex(color)),
            ringColor: color,
            child: Container(
              width: ColorPickerRow.kSwatchSize,
              height: ColorPickerRow.kSwatchSize,
              decoration: BoxDecoration(
                color: color,
                borderRadius: BorderRadius.circular(ColorPickerRow.kSwatchRadius),
              ),
              child: _selectedColor == color
                  // 勾选色跟随主题：深色下是近黑、浅色下是白，与 accent 底上的前景
                  // 同口径（原先写死 cBg，浅色色块上的近黑勾对比不稳定）。
                  ? Icon(Icons.check_rounded, size: 13, color: tc.onAccent)
                  : null,
            ),
          ),
      ],
    );
  }
}

class _Swatch extends StatefulWidget {
  const _Swatch({
    required this.selected,
    required this.onTap,
    required this.ringColor,
    required this.child,
    this.tooltip,
  });

  final bool selected;
  final VoidCallback onTap;
  final Color ringColor;
  final Widget child;
  final String? tooltip;

  @override
  State<_Swatch> createState() => _SwatchState();
}

class _SwatchState extends State<_Swatch> {
  bool _hovering = false;

  @override
  Widget build(BuildContext context) {
    final tc = ThemeColors.of(context);
    final ring = widget.selected
        ? widget.ringColor
        : (_hovering ? tc.borderHover : Colors.transparent);
    Widget swatch = MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovering = true),
      onExit: (_) => setState(() => _hovering = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: animFast,
          width: ColorPickerRow.kSwatchRingSize,
          height: ColorPickerRow.kSwatchRingSize,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(rMedium),
            border: Border.all(
                color: ring, width: ColorPickerRow.kSwatchRingWidth),
          ),
          child: Center(child: widget.child),
        ),
      ),
    );
    if (widget.tooltip != null) {
      swatch = Tooltip(message: widget.tooltip!, child: swatch);
    }
    return swatch;
  }
}
