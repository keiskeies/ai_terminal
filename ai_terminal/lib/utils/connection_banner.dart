import 'dart:math' as math;

const String _yes = '✓';
const String _no = '✗';

/// 横幅里的一行「标签 : 取值」。
class BannerRow {
  const BannerRow(this.label, {this.value = '', this.ok});

  final String label;

  /// 冒号后的补充说明，可空。
  final String value;

  /// 有值时在冒号后渲染 ✓ / ✗。
  final bool? ok;

  String render() {
    final symbol = ok == null ? '' : (ok! ? _yes : _no);
    final text = [symbol, value].where((s) => s.isNotEmpty).join(' ');
    return '$label: $text';
  }
}

/// 把连接信息排成等宽框，版式对齐 MobaXterm 的登录横幅。
///
/// 对齐依据必须是显示宽度而不是 `String.length`：终端按 wcwidth 推进光标，
/// 一个汉字占 2 列，按字符数补空格会让框线逐行错位。取值一律截断而不是换行
/// ——一换行框就散了。
///
/// 行数只由 title / rows / footnotes 决定，与 [build] 的 `columns` 无关：同一份
/// 内容在任何列数下都是同样的行数。分屏改窄后按新列数重打一遍横幅时，页面靠这
/// 个不变量把旧框整块替换掉（见 `banner_rebuild.dart` 的 `rebuildBannerBlock`）。
class ConnectionBanner {
  ConnectionBanner._();

  /// [columns] 传终端实测列数；夹到 [minWidth] 与 [maxWidth] 之间。
  ///
  /// 下限按"分屏真的能有多窄"取：4 分屏在手机上一屏只有 40 列（真机实测
  /// `stty size` = 40 72），4 列时标签 + ✓ 仍放得下。原下限 46 高于这个列数，等于
  /// 承诺了一个画不出的宽度 —— 终端会把整块 reflow 成双倍行数、右框线落到可视区外，
  /// 看起来就是"框缺了右边"。低于此列数时取值截成省略号，取舍是框完整优先于取值完整。
  static String build({
    required int columns,
    required List<String> title,
    required String session,
    required List<BannerRow> rows,
    List<String> footnotes = const [],
    int minWidth = 20,
    int maxWidth = 76,
  }) {
    final width = math.max(minWidth, math.min(columns, maxWidth));
    final inner = width - 2;
    final b = StringBuffer()..writeln(_rule('┌', '┐', inner));
    for (final t in title) {
      _center(b, '• $t •', inner);
    }
    b.writeln(_rule('├', '┤', inner));
    _center(b, '⮞ $session', inner);
    for (final r in rows) {
      _left(b, r.render(), inner);
    }
    if (footnotes.isNotEmpty) {
      b.writeln(_rule('├', '┤', inner));
      for (final f in footnotes) {
        _left(b, f, inner);
      }
    }
    b.writeln(_rule('└', '┘', inner));
    // 终端里裸 LF 只下移行、不归零列，下一行会接着上一行的列位写，整个框就斜了
    return b.toString().replaceAll('\n', '\r\n');
  }

  static String _rule(String left, String right, int inner) =>
      '$left${'─' * math.max(0, inner)}$right';

  static void _center(StringBuffer b, String text, int inner) {
    final t = truncateToWidth(text, inner);
    final lead = math.max(0, (inner - displayWidth(t)) ~/ 2);
    b.writeln('│${' ' * lead}$t${' ' * math.max(0, inner - lead - displayWidth(t))}│');
  }

  static void _left(StringBuffer b, String text, int inner) {
    final t = truncateToWidth(text, inner - 2);
    b.writeln('│ $t${' ' * math.max(0, inner - 2 - displayWidth(t))} │');
  }
}

/// 终端意义上的显示宽度：控制符与组合字符 0 列，东亚宽字符 2 列，其余 1 列。
///
/// 与 xterm 的 wcwidth 表保持一致，框线才能对得齐。
int displayWidth(String s) => s.runes.fold<int>(0, (a, r) => a + _codeWidth(r));

/// 截到 [maxCols] 列以内，超出的部分用省略号收尾。
String truncateToWidth(String s, int maxCols) {
  if (maxCols <= 0) return '';
  if (displayWidth(s) <= maxCols) return s;
  final buf = StringBuffer();
  var w = 0;
  final budget = maxCols - 1;
  for (final r in s.runes) {
    final cw = _codeWidth(r);
    if (w + cw > budget) break;
    buf.writeCharCode(r);
    w += cw;
  }
  return '$buf…';
}

int _codeWidth(int rune) {
  if (rune == 0) return 0;
  if (rune < 0x20 || (rune >= 0x7f && rune < 0xa0)) return 0;
  if (rune >= 0x0300 && rune <= 0x036f) return 0;
  if (rune >= 0x1100 &&
      (rune <= 0x115f ||
          rune == 0x2329 ||
          rune == 0x232a ||
          (rune >= 0x2e80 && rune <= 0xa4cf && rune != 0x303f) ||
          (rune >= 0xac00 && rune <= 0xd7a3) ||
          (rune >= 0xf900 && rune <= 0xfaff) ||
          (rune >= 0xfe30 && rune <= 0xfe6f) ||
          (rune >= 0xff00 && rune <= 0xff60) ||
          (rune >= 0xffe0 && rune <= 0xffe6) ||
          (rune >= 0x20000 && rune <= 0x3fffd))) {
    return 2;
  }
  return 1;
}
