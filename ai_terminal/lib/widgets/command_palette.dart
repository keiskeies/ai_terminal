import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/constants.dart';
import '../core/theme_colors.dart';
import '../core/ui_text.dart';
import 'instrument.dart';

/// 设计稿 .palette：宽上限 520px，窄屏占 92%。
const double kPaletteMaxWidth = 520;
const double kPaletteWidthFactor = 0.92;

/// 设计稿 .palette：距顶 60px（贴顶栏下沿，而不是飘在屏幕正中）。
const double kPaletteTopOffset = 60;

/// 设计稿 .palette：结果区最多占视口高度 60%。
const double kPaletteMaxHeightFactor = 0.6;

/// 设计稿 .pal-in：输入行高 46px。
const double kPaletteInputHeight = 46;

/// 输入行 46 + 底栏 ~26 + 分隔线/列表内边距，从 60% 视口高度里扣掉的固定开销。
const double kPaletteChromeHeight = 92;

/// 设计稿 .pal-it：条目最小高度 34px。
const double kPaletteRowMinHeight = 34;

/// 设计稿 .pal-it[aria-selected]：左侧 2px 运行蓝内嵌条。
const double kPaletteSelectedBarWidth = 2;

/// 设计稿 .pal-in：光标宽 2px、运行蓝（终端式光标）。
const double kPaletteCursorWidth = 2;

/// 设计稿 .pal-sec：分组标题 10px 大写、字距 0.09em。
const double kPaletteGroupFontSize = fMini;

/// 设计稿 .pal-foot：底栏提示 10.5px、字距 0.03em。
const double kPaletteFooterFontSize = 10.5;
const double kPaletteFooterTracking = 0.03;

/// 命令面板条目。
///
/// 面板本身不知道终端/主机/页面的概念：调用方把每种能力翻译成一个条目并
/// 带上 [onRun]，面板只负责检索与键盘导航。这样新增入口不用改面板。
class CommandPaletteEntry {
  const CommandPaletteEntry({
    required this.label,
    required this.onRun,
    this.subtitle,
    this.icon = Icons.terminal,
    this.group = '',
    this.keywords = const [],
  });

  final String label;
  final String? subtitle;
  final IconData icon;

  /// 分组标题（主机 / 快捷命令 / 页面 / 操作）。空串表示不分组。
  final String group;

  /// 额外检索词：别名、英文写法等，命中后仍能匹配到条目。
  final List<String> keywords;

  /// 选中后执行（面板已关闭）。
  final VoidCallback onRun;
}

/// Ctrl+K 命令面板：把「主机 / 命令 / 页面 / 操作」收进一个零占位的浮层入口。
///
/// 检索用「子串 + 子序列」两级打分，够快也够直观；不用模糊库是为了不把
/// 一个几百条目的列表拖进依赖。
class CommandPalette extends StatefulWidget {
  const CommandPalette({super.key, required this.entries, this.placeholder});

  final List<CommandPaletteEntry> entries;
  final String? placeholder;

  /// 打开面板；返回时条目已执行。
  static Future<void> show(
    BuildContext context, {
    required List<CommandPaletteEntry> entries,
    String? placeholder,
  }) {
    // v4：蒙层由 InstrumentScrim 画（66% 底 + 扫描线），所以路由 barrier 本身
    // 透明；点蒙层空白处仍可关闭（与原先 barrierDismissible 行为一致）。
    final tc = ThemeColors.of(context);
    return showDialog(
      context: context,
      barrierColor: tc.scrim.withValues(alpha: 0),
      builder: (routeContext) => Stack(
        fit: StackFit.expand,
        children: [
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => Navigator.of(routeContext).maybePop(),
            child: const InstrumentScrim(),
          ),
          CommandPalette(entries: entries, placeholder: placeholder),
        ],
      ),
    );
  }

  @override
  State<CommandPalette> createState() => _CommandPaletteState();
}

class _CommandPaletteState extends State<CommandPalette> {
  final _controller = TextEditingController();
  // 方向/回车/Esc 必须挂在输入框自己的 focusNode 上：TextField 内部的
  // text-editing Actions 会先吃掉方向键（光标移动），祖先 Focus 的
  // onKeyEvent 根本轮不到。节点自身的 onKeyEvent 在那些 Actions 之前。
  final FocusNode _fieldNode = FocusNode();
  List<PaletteMatch> _results = [];
  int _selected = 0;

  @override
  void initState() {
    super.initState();
    _fieldNode.onKeyEvent = _onKey;
    _requery('');
  }

  @override
  void dispose() {
    _controller.dispose();
    _fieldNode.dispose();
    super.dispose();
  }

  void _requery(String query) {
    setState(() {
      _results = rankPaletteEntries(widget.entries, query);
      _selected = 0;
    });
  }

  void _runSelected() => _run(_selected);

  void _run(int index) {
    if (_results.isEmpty) return;
    final entry = _results[index.clamp(0, _results.length - 1)].entry;
    Navigator.of(context).pop();
    entry.onRun();
  }

  void _move(int delta) {
    if (_results.isEmpty) return;
    setState(() {
      final n = _results.length;
      _selected = (_selected + delta) % n;
      if (_selected < 0) _selected += n;
    });
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.escape) {
      Navigator.of(context).pop();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowDown) {
      _move(1);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowUp) {
      _move(-1);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.tab) {
      _move(event is KeyDownEvent && HardwareKeyboard.instance.isShiftPressed
          ? -1
          : 1);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter) {
      _runSelected();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final tc = ThemeColors.of(context);
    final size = MediaQuery.sizeOf(context);
    final maxH = size.height * kPaletteMaxHeightFactor;
    // 状态栏/刘海区域不压住面板顶沿（桌面为 0，仍保持 60px 顶距）。
    final topInset = MediaQuery.paddingOf(context).top;

    // 设计稿 .palette：s3 底（tc.cardElevated）+ r4 + 强描边 + 浮层投影，
    // 距顶 60px、宽 min(520, 92%)、输入行 46px。
    return LayoutBuilder(
      builder: (context, c) {
        final width = math.min(kPaletteMaxWidth, c.maxWidth * kPaletteWidthFactor);
        return Align(
          alignment: Alignment.topCenter,
          child: Padding(
            padding: EdgeInsets.only(top: kPaletteTopOffset + topInset),
            child: SizedBox(
              width: width,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(rFloat),
                  // 设计稿 .palette：1px 强描边（line-strong）+ 浮层投影；
                  // 投影走 v4 唯一允许的浮层阴影 tc.shadowFloat。
                  border: Border.all(color: tc.borderStrong, width: 1),
                  boxShadow: tc.shadowFloat,
                ),
                child: Material(
                  color: tc.cardElevated,
                  borderRadius: BorderRadius.circular(rFloat),
                  // 1px 强描边压在 Material 外侧：Material 自带 clip 会把
                  // Border 的圆角裁齐，放进 DecoratedBox 才有完整一圈。
                  clipBehavior: Clip.antiAlias,
                  child: Focus(
                    // 按键只在这里拦方向/回车/Esc；焦点归输入框本身（autofocus），
                    // 之前把 autofocus 挂在外层 Focus 上会让输入框永远拿不到焦点，
                    // 打字全部落空。祖先节点仍在按键冒泡链上，方向键照常处理。
                    onKeyEvent: _onKey,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 14),
                          child: SizedBox(
                            height: kPaletteInputHeight,
                            child: Row(
                              children: [
                                Icon(Icons.search_rounded,
                                    size: 15, color: tc.textSub),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: TextField(
                                    controller: _controller,
                                    focusNode: _fieldNode,
                                    autofocus: true,
                                    cursorColor: tc.run,
                                    cursorWidth: kPaletteCursorWidth,
                                    style: TextStyle(
                                        color: tc.textMain, fontSize: fBody),
                                    decoration: InputDecoration(
                                      isDense: true,
                                      border: InputBorder.none,
                                      enabledBorder: InputBorder.none,
                                      focusedBorder: InputBorder.none,
                                      filled: false,
                                      contentPadding: EdgeInsets.zero,
                                      hintText: widget.placeholder ??
                                          UiText.t('搜索主机 / 命令 / 页面 / 操作…',
                                              'Search hosts / commands / pages / actions…'),
                                      hintStyle: TextStyle(
                                          color: tc.textMuted, fontSize: fBody),
                                    ),
                                    onChanged: _requery,
                                  ),
                                ),
                                _kbd(tc, 'Esc'),
                              ],
                            ),
                          ),
                        ),
                        Divider(color: tc.hairline, height: 1),
                        if (_results.isEmpty)
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 16),
                            child: Center(
                              child: Text(UiText.t('没有匹配项', 'No matches'),
                                  style: TextStyle(
                                      fontSize: fSmall, color: tc.textMuted)),
                            ),
                          )
                        else
                          ConstrainedBox(
                            constraints: BoxConstraints(
                                maxHeight: maxH - kPaletteChromeHeight),
                            child: ListView.builder(
                              shrinkWrap: true,
                              padding: const EdgeInsets.all(6),
                              itemCount: _results.length,
                              itemBuilder: (context, index) {
                                final s = _results[index];
                                return _PaletteRow(
                                  entry: s.entry,
                                  selected: index == _selected,
                                  showGroup: s.showGroup,
                                  hoverIndex: index,
                                  onHover: (i) {
                                    if (i != _selected) {
                                      setState(() => _selected = i);
                                    }
                                  },
                                  onTap: () => _run(index),
                                );
                              },
                            ),
                          ),
                        // 快捷键提示（设计稿 .pal-foot）：细线分隔 + mono 提示。
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 12, vertical: 7),
                          decoration: BoxDecoration(
                            border: Border(top: BorderSide(color: tc.hairline)),
                          ),
                          child: Row(
                            children: [
                              _footHint(tc, '↑↓', UiText.t('选择', 'select')),
                              const SizedBox(width: 12),
                              _footHint(tc, 'Enter', UiText.t('执行', 'run')),
                              const SizedBox(width: 12),
                              _footHint(tc, 'Esc', UiText.t('关闭', 'close')),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class PaletteMatch {
  PaletteMatch(this.entry, this.score);

  final CommandPaletteEntry entry;
  final int score;
  bool showGroup = false;
}

class _PaletteRow extends StatelessWidget {
  const _PaletteRow({
    required this.entry,
    required this.selected,
    required this.showGroup,
    required this.hoverIndex,
    required this.onHover,
    required this.onTap,
  });

  final CommandPaletteEntry entry;
  final bool selected;
  final bool showGroup;
  final int hoverIndex;
  final ValueChanged<int> onHover;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final tc = ThemeColors.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (showGroup)
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 8, 14, 4),
            child: Text(
              entry.group.toUpperCase(),
              style: TextStyle(
                fontSize: kPaletteGroupFontSize,
                fontFamily: kMonoFontFamily,
                fontFamilyFallback: kMonoFontFallback,
                color: tc.textMuted,
                fontWeight: FontWeight.w500,
                letterSpacing: kPaletteGroupFontSize * kTrackingLabel,
              ),
            ),
          ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6),
          child: MouseRegion(
            onEnter: (_) => onHover(hoverIndex),
            child: GestureDetector(
              onTap: onTap,
              child: Container(
                // 设计稿 .pal-it[aria-selected]：s4 底 + 左侧 2px 运行蓝内嵌条
                // （选中态不再是蓝色 was h，避免整行被染色读成按钮）。
                constraints:
                    const BoxConstraints(minHeight: kPaletteRowMinHeight),
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 7),
                decoration: BoxDecoration(
                  color: selected ? tc.surface : null,
                  borderRadius: BorderRadius.circular(rSmall),
                  border: selected
                      ? Border(
                          left: BorderSide(
                              color: tc.run, width: kPaletteSelectedBarWidth))
                      : null,
                ),
                child: Row(
                  children: [
                    // 类型徽章（.pal-type）：两字组名缩写，扫一眼知道命中的是什么
                    if (entry.group.isNotEmpty) ...[
                      Container(
                        constraints: const BoxConstraints(minWidth: 32),
                        padding: const EdgeInsets.symmetric(horizontal: 5),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(rXSmall),
                          border: Border.all(color: tc.border),
                        ),
                        child: Text(_typeBadge(entry.group),
                            textAlign: TextAlign.center,
                            style: TextStyle(
                                fontSize: fMicro,
                                fontFamily: kMonoFontFamily,
                                fontFamilyFallback: kMonoFontFallback,
                                color: tc.textSub)),
                      ),
                      const SizedBox(width: 9),
                    ],
                    Icon(entry.icon,
                        size: 15,
                        color: selected ? tc.accent : tc.textSub),
                    const SizedBox(width: 9),
                    // .pal-name 是 flex:none（自然宽度、不拉伸），.pal-sub 才
                    // flex:1 吃掉剩余空间靠左排。之前把 subtitle 右对齐，读起来
                    // 像两列没对齐的表格，和设计稿的「名字+副标题」节奏不一致。
                    Flexible(
                      child: Text(entry.label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: fBody,
                            color: tc.textMain,
                            fontWeight:
                                selected ? FontWeight.w600 : FontWeight.w400,
                          )),
                    ),
                    if (entry.subtitle != null) ...[
                      const SizedBox(width: 9),
                      Expanded(
                        child: Text(entry.subtitle!,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                fontFamily: kMonoFontFamily,
                                fontFamilyFallback: kMonoFontFallback,
                                fontSize: fMicro,
                                color: tc.textMuted)),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// 组名 → 徽章缩写：徽章只有 ~32px 宽，长组名取前两字。
String _typeBadge(String group) {
  const map = {
    '操作': '操作',
    '页面': '页面',
    '主机': '主机',
    '快捷命令': '命令',
    '工作流': '工作',
    'Actions': 'ACT',
    'Pages': 'PG',
    'Snippets': 'CMD',
    'Runbooks': 'RUN',
  };
  final s = map[group] ?? group;
  return s.length <= 2 ? s : s.substring(0, 2);
}

Widget _footHint(ThemeColors tc, String key, String label) {
  return Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      _kbd(tc, key),
      const SizedBox(width: 5),
      Text(label,
          style: TextStyle(
              fontSize: kPaletteFooterFontSize,
              fontFamily: kMonoFontFamily,
              fontFamilyFallback: kMonoFontFallback,
              letterSpacing: kPaletteFooterFontSize * kPaletteFooterTracking,
              color: tc.textMuted)),
    ],
  );
}

Widget _kbd(ThemeColors tc, String text) {
  return Container(
    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
    decoration: BoxDecoration(
      // 设计稿 .kbd：r2、s1 底（tc.card）+ 细边、mono 10。
      color: tc.card,
      borderRadius: BorderRadius.circular(rXSmall),
      border: Border.all(color: tc.border),
    ),
    child: Text(text,
        style: TextStyle(
            fontSize: fMini,
            fontFamily: kMonoFontFamily,
            fontFamilyFallback: kMonoFontFallback,
            color: tc.textMuted)),
  );
}

/// 检索打分：完整子串 > 词首前缀 > 子序列；分数相同保持原顺序。
///
/// 纯函数，便于单测覆盖「别名命中」「无匹配」与分组标记。
List<PaletteMatch> rankPaletteEntries(
    List<CommandPaletteEntry> entries, String rawQuery) {
  final query = rawQuery.trim().toLowerCase();
  final scored = <PaletteMatch>[];
  for (final e in entries) {
    if (query.isEmpty) {
      scored.add(PaletteMatch(e, 0));
      continue;
    }
    final label = e.label.toLowerCase();
    final subtitle = (e.subtitle ?? '').toLowerCase();
    int? best;
    if (label.startsWith(query)) {
      best = 100;
    } else if (label.contains(query)) {
      best = 70;
    } else if (subtitle.contains(query)) {
      best = 50;
    } else if (e.keywords.any((k) => k.toLowerCase().contains(query))) {
      best = 45;
    } else if (_isSubsequence(query, label)) {
      best = 20;
    }
    if (best != null) scored.add(PaletteMatch(e, best));
  }
  if (query.isEmpty) {
    // 无输入时按分组原序展示，只给每个分组的第一条打组标题
    _markGroups(scored);
    return scored;
  }
  scored.sort((a, b) => b.score.compareTo(a.score));
  _markGroups(scored);
  return scored;
}

void _markGroups(List<PaletteMatch> scored) {
  String? prev;
  for (final s in scored) {
    s.showGroup = s.entry.group.isNotEmpty && s.entry.group != prev;
    prev = s.entry.group.isEmpty ? prev : s.entry.group;
  }
}

bool _isSubsequence(String needle, String haystack) {
  if (needle.isEmpty) return true;
  if (needle.length > haystack.length) return false;
  var i = 0;
  for (var j = 0; j < haystack.length && i < needle.length; j++) {
    if (haystack[j] == needle[i]) i++;
  }
  return i == needle.length;
}
