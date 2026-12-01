import 'package:xterm/xterm.dart';

import 'connection_banner.dart';

/// 横幅框在首列出现的框线码点：`┌ │ ├ └`。
const int _topLeft = 0x250c;
const int _bottomLeft = 0x2514;
const Set<int> _frameLeft = {0x250c, 0x2502, 0x251c, 0x2514};

/// 终端 buffer 里那一整块横幅框。
class BannerBlock {
  const BannerBlock({
    required this.top,
    required this.physical,
    required this.logical,
    required this.closed,
  });

  /// 块顶在 buffer 中的绝对行号（0 基，含 scrollback）。
  final int top;

  /// 块占的物理行数。reflow 之后一条宽行会拆成两行，所以这个数会大于 [logical]，
  /// 正是「右竖线跑到下一行」的形态。
  final int physical;

  /// 首列是框线的行数，也就是横幅真正的行数。
  final int logical;

  /// 走行是否收在一条 `└` 上。用来排掉用户命令输出里那些同样以 `┌` 开头的行
  /// （`tree`、`top` 的表格边框都是这个形状）。
  final bool closed;
}

/// 从 buffer 底部往上找最近一块横幅框。
///
/// 从下往上：重连会再打一块，靠下那块才是当前连接的。走行依据是「首列是框线」或
/// 「本行是上一行的折行续行」——框已经散掉时 `isWrapped` 续行的首列是横线段而不是
/// 框线，只认框线会在第一处折行就断掉。
BannerBlock? detectBannerBlock(Terminal term) {
  final buffer = term.buffer;
  for (var y = buffer.height - 1; y >= 0; y--) {
    final line = buffer.lines[y];
    if (line.isWrapped || line.getTrimmedLength() == 0) continue;
    if (line.getCodePoint(0) != _topLeft) continue;
    var i = y;
    var logical = 0;
    var sawBottom = false;
    while (i < buffer.height) {
      final l = buffer.lines[i];
      final first = l.getTrimmedLength() == 0 ? 0 : l.getCodePoint(0);
      final frameStart = _frameLeft.contains(first);
      if (!frameStart && !l.isWrapped) break;
      if (frameStart) {
        logical++;
        sawBottom = first == _bottomLeft;
      }
      i++;
      // `└` 那条横线也会被折出去：续行算进块里，续行之后立刻收口
      if (sawBottom && (i >= buffer.height || !buffer.lines[i].isWrapped)) break;
    }
    return BannerBlock(
        top: y, physical: i - y, logical: logical, closed: sawBottom);
  }
  return null;
}

/// 分屏把屏切窄之后，按 [columns] 把 buffer 里那一整块横幅就地重画一遍；没改动
/// 就返回 false。
///
/// 症状：横幅只在建连时按当时的列数打一次，分屏把这一屏切窄后 xterm 的 reflow 会
/// 把每条超宽行拆成两行，右竖线于是掉到下一行开头 —— 看着就是「框缺了右边」。重画
/// 成 [columns] 宽的同一块框即可修好，结果与「一开始就按这个列数打印」逐格一致。
///
/// 必须在 [Terminal.resize] 回调 onResize 的那一刻调用，且只能改单元格、不能
/// `Terminal.write`：
///  * xterm 先回调 onResize 再做 reflow（terminal.dart:362 对 365），此刻块还没被
///    拆散（物理行数 == 逻辑行数），逐行覆盖即可；反过来若等 reflow 之后再修，行已
///    经拆散、行数不等，就得删行才补得齐，而删行会把可视区底部的历史挪进块里。
///  * 新写的行只有新列数那么长，reflow 的判定是「trim 后比新宽度长才拆」，因此修完
///    的那一块不会再被同一次 reflow 拆掉 —— 前提是把整行旧格子抹干净，见下面的注释。
///  * onResize 是在 `RenderTerminal.performLayout` 里跑到的。`Terminal.write` 会
///    notifyListeners → markNeedsLayout，而 Flutter 对「render object 在自己的
///    performLayout 里把自己重新弄脏」是直接抛错的（object.dart 的
///    _debugCanPerformMutations）。直接改 BufferLine 不通知任何人，而 performLayout
///    收尾必定 markNeedsPaint（object.dart:2939），这一帧照样重绘。
///
/// 行内容不是自己拼字符串写进真屏，而是喂给一个一次性的 [Terminal]（关掉 reflow，
/// 高度多留一行以保证永不滚动）解析，再把它的行整段 `copyFrom` 过来：横幅的 ANSI
/// 配色、宽字符占格、折行标记全部由 xterm 自己算，与「一开始就按这个列数打印」得到
/// 的单元格逐字节相同；真终端的光标、滚动位置与 alt 屏状态一次都不碰。
///
/// 以下情形一律原样返回 false，宁可留着歪框也不动别的内容：处在 alt 屏、块没收口
/// 在 `└`（疑似误检别人的框）、块已经散过、屏幕上的框已经是这个列数该占的宽度（无
/// 事可做）、行数与横幅对不上、新框里有任何一行比这一屏还宽（重画照样会散）。
bool rebuildBannerBlock(
  Terminal term, {
  required int columns,
  required String Function(int columns) render,
}) {
  final buffer = term.buffer;
  if (term.isUsingAltBuffer) return false;
  final block = detectBannerBlock(term);
  if (block == null || !block.closed) return false;
  if (block.physical != block.logical) return false;

  final rows = render(columns).replaceAll('\r\n', '\n').split('\n');
  if (rows.isNotEmpty && rows.last.isEmpty) rows.removeLast();
  if (rows.isEmpty || rows.length != block.logical) return false;
  // 列数低于横幅下限时框比屏还宽，重画照样会散
  if (rows.any((row) => displayWidth(row) > columns)) return false;
  // 屏幕上的框已经是这个列数该有宽度 → 无事可做（合并分屏回到原列数会走到这里）
  final frameWidth = displayWidth(rows.first);
  if (buffer.lines[block.top].getTrimmedLength() == frameWidth) return false;

  // 高度多给一行：任何一行都填不满到底部，index() 就不会 push 新行，第 i 行永远
  // 落在绝对行 i，取行时无需管滚动。
  final engine = Terminal(reflowEnabled: false);
  engine.resize(columns, rows.length + 1);
  engine.write(rows.join('\r\n'));
  final src = engine.buffer;
  // onResize 先于 resize 落定，所以这里读到的仍是旧列数 —— 也正是紧随其后的 reflow
  // 拿去量行长的那个数（terminal.dart:365 把 _viewWidth 当 oldWidth 传给 reflow）。
  final oldWidth = term.viewWidth;
  for (var i = 0; i < rows.length; i++) {
    final srcLine = src.lines[i];
    final dstLine = buffer.lines[block.top + i];
    // 先把行撑到旧列数再整行抹平：BufferLine 缩短时不清零，尾部留着上一时代的残格，
    // 而 eraseRange 的终点被当前行长夹住，不先撑开就够不到那一段。残格会让 reflow 量
    // 出旧列数的行长 —— 它判定「比新宽度长才拆」，于是照旧拆行，修了等于没修。
    dstLine.resize(oldWidth);
    dstLine.eraseRange(0, oldWidth, CursorStyle.empty);
    dstLine.copyFrom(srcLine, 0, 0, srcLine.getTrimmedLength(columns));
    dstLine.resize(columns);
    dstLine.isWrapped = false;
  }
  return true;
}
