import 'package:flutter/material.dart';

import '../core/constants.dart';
import '../core/theme_colors.dart';
import '../core/ui_text.dart';

/// 设置搜索框的固定高度。
///
/// 取自原搜索框（改前抽屉与整页各自硬编码的 36）：36 刚好容下 32px 的图标位
/// 加 1px 上下边框，再窄会把图标顶到边框；再高则比抽屉顶栏（44）还抢空间。
const double kSettingsSearchFieldHeight = 36;

/// 搜索框内搜索图标 / 清空图标占的方形槽位。
///
/// 图标本身 15px，槽位 32px：保证触控区不小于 Material 对图标按钮的最小
/// 视觉密度，同时不把文字输入区挤出 360 宽屏。
const double _kSearchIconSlot = 32;
const double _kSearchIconSize = 15;

/// 设置类搜索框（抽屉五分区与整页设置页共用）。
///
/// 以前抽屉与设置页各写了一份几乎逐字相同的实现，改一处忘一处就会出现
/// 「抽屉有 ✕、整页没有」这类漂移；这里收敛为一份，差异只通过回调表达：
/// - [onChanged]：查询词变化（含点 ✕ 清空）后由调用方决定怎么刷新（重绘 / 展开命中组）。
/// - [onCleared]：点击 ✕ 时的额外清理（抽屉要顺带清 `_searchExpanded`）；
///   控制器清空与焦点回到输入框由本组件负责，调用方不用重复写。
class SettingsSearchField extends StatefulWidget {
  const SettingsSearchField({
    super.key,
    required this.controller,
    required this.focusNode,
    required this.onChanged,
    this.hint,
    this.onCleared,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final ValueChanged<String> onChanged;

  /// 占位文案；不传时是设置项的通用提示。
  final String? hint;

  /// 清空后的额外状态清理（控制器自带内容的清理不在此处）。
  final VoidCallback? onCleared;

  @override
  State<SettingsSearchField> createState() => _SettingsSearchFieldState();
}

class _SettingsSearchFieldState extends State<SettingsSearchField> {
  @override
  void initState() {
    super.initState();
    // 外部直接改 controller（例如清空查询词）也要刷新 ✕ 的显隐；TextField 自己
    // 只监听 onChanged，不会因为 controller.clear() 回调它。
    widget.controller.addListener(_onTextChanged);
  }

  @override
  void didUpdateWidget(covariant SettingsSearchField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onTextChanged);
      widget.controller.addListener(_onTextChanged);
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onTextChanged);
    super.dispose();
  }

  /// controller 文本变化（输入 / 程序清空）时重建，让尾部 ✕ 跟着显隐。
  void _onTextChanged() {
    if (mounted) setState(() {});
  }

  /// 点 ✕：清空控制器、通知调用方按空查询刷新，并把焦点还给输入框。
  ///
  /// 必须再发一次 [SettingsSearchField.onChanged]('')：controller.clear() 不触发
  /// TextField.onChanged，整页设置页与抽屉都靠回调刷新命中列表与「已修改」区。
  void _clear() {
    widget.controller.clear();
    widget.onCleared?.call();
    widget.onChanged('');
    widget.focusNode.requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    final tc = ThemeColors.of(context);
    OutlineInputBorder border(Color c) => OutlineInputBorder(
          borderRadius: BorderRadius.circular(rSmall),
          borderSide: BorderSide(color: c),
        );
    // 有内容时尾部给一个 ✕：设置分区的搜索会改变列表结构（未命中的组直接
    // 消失），没有清空出口就只能一个字一个字退格。
    final hasText = widget.controller.text.isNotEmpty;
    return SizedBox(
      height: kSettingsSearchFieldHeight,
      child: TextField(
        controller: widget.controller,
        focusNode: widget.focusNode,
        onChanged: widget.onChanged,
        style: TextStyle(fontSize: fSmall, color: tc.textMain),
        decoration: InputDecoration(
          isDense: true,
          hintText: widget.hint ?? UiText.t('搜索设置项', 'Search settings'),
          hintStyle: TextStyle(fontSize: fSmall, color: tc.textMuted),
          prefixIcon:
              Icon(Icons.search_rounded, size: _kSearchIconSize, color: tc.textSub),
          prefixIconConstraints: const BoxConstraints(
              minWidth: _kSearchIconSlot, minHeight: _kSearchIconSlot),
          suffixIcon: hasText
              ? Tooltip(
                  message: UiText.t('清除搜索', 'Clear search'),
                  child: Semantics(
                    button: true,
                    label: UiText.t('清除搜索', 'Clear search'),
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: _clear,
                      child: Icon(Icons.close_rounded,
                          size: _kSearchIconSize, color: tc.textMuted),
                    ),
                  ),
                )
              : null,
          suffixIconConstraints: const BoxConstraints(
              minWidth: _kSearchIconSlot, minHeight: _kSearchIconSlot),
          contentPadding:
              const EdgeInsets.symmetric(horizontal: 10, vertical: 0),
          filled: true,
          fillColor: tc.surface,
          border: border(tc.border),
          enabledBorder: border(tc.border),
          focusedBorder: border(tc.brand),
        ),
      ),
    );
  }
}

/// 设置搜索无命中时的空态行。
///
/// 抽屉与整页设置页共用同一份文案（走同一对 UiText 字符串），不会出现
/// 「抽屉说没有叫 X 的设置、整页说别的」。
class SettingsSearchEmptyState extends StatelessWidget {
  const SettingsSearchEmptyState({
    super.key,
    required this.query,
    this.padding = const EdgeInsets.only(top: pSmall, bottom: pStandard),
  });

  final String query;

  /// 外部留白：抽屉紧跟在搜索框后面只需要下边距，整页需要上下都留。
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final tc = ThemeColors.of(context);
    return Padding(
      padding: padding,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            UiText.t('没有叫「$query」的设置', 'No setting matches "$query"'),
            style: TextStyle(fontSize: fSmall, color: tc.textSub),
          ),
          const SizedBox(height: pXSmall),
          Text(
            UiText.t(
              '可搜组名或选项名，例如：终端、模型、超时、MCP',
              'Search a group or option, e.g. terminal, model, timeout, MCP',
            ),
            style: TextStyle(fontSize: fMicro, color: tc.textMuted),
          ),
        ],
      ),
    );
  }
}
