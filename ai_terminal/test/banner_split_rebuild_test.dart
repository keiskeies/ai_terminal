// 分屏改窄后横幅框的重建证据。
//
// 判据不是「我以为框对齐了」，而是三条互不依赖的：
//  1) 反向对照：同一段输入不挂修补回调，框必须真的散（物理行数 > 逻辑行数），否则
//     下面的测试在任何输入下都恒真，等于没测；
//  2) 逐格相等：重建后的整块文本，必须与「一开始就按那个列数打印」的终端逐字符一致 ——
//     不是「看着像」，是同一个 xterm 解析同一份内容得到的同一份单元格；
//  3) 行数守恒：重建只在原位覆盖，不新增也不吞掉了行，块下面那行提示符还得在原位。
import 'package:flutter_test/flutter_test.dart';
import 'package:xterm/xterm.dart' as xterm;

import 'package:ai_terminal/models/host_config.dart';
import 'package:ai_terminal/services/ssh_service.dart';
import 'package:ai_terminal/utils/banner_rebuild.dart';
import 'package:ai_terminal/utils/connection_banner.dart' show displayWidth;

final _config = HostConfig.create(
  id: 'h1',
  name: '演示',
  host: '192.168.1.5',
  username: 'cjm',
  authType: 'password',
);

String _banner(int columns) => SSHService.bannerFor(
      config: _config,
      appVersion: '1.5.5',
      osInfo: 'Linux 5.10.134 (Alibaba Cloud Linux 3)',
      shellKind: RemoteShellKind.posix,
      serverVersion: 'SSH-2.0-OpenSSH_8.0',
      columns: columns,
    );

/// 块内每一行的文本（去掉尾部空格），用于整块比对。
List<String> _blockText(xterm.Terminal term, BannerBlock block) {
  final out = <String>[];
  for (var i = 0; i < block.physical; i++) {
    final line = term.buffer.lines[block.top + i];
    out.add(line.getText(0, line.getTrimmedLength()));
  }
  return out;
}

/// 按真实时序构造一块屏：建连时占 [widths] 第一档，随后逐档 resize。
///
/// 修补挂在 onResize 上，正是 terminal_page 里那条回调的位置：xterm 先回调 onResize
/// 再做 reflow，所以这里跑到的时机与真机一致（resize 里读到的 viewWidth 仍是旧值）。
xterm.Terminal _screen({
  required List<int> widths,
  required bool repair,
  int rows = 40,
}) {
  late final xterm.Terminal term;
  term = xterm.Terminal();
  term.onOutput = (_) {};
  if (repair) {
    term.onResize = (w, h, _, __) =>
        rebuildBannerBlock(term, columns: w, render: _banner);
  }
  term.resize(widths.first, rows);
  // 与建连尾部一致：清屏 → 横幅 → 提示符
  term.write('\x1b[2J\x1b[H${_banner(widths.first)}\r\n\$ ');
  for (final w in widths.skip(1)) {
    term.resize(w, rows);
  }
  return term;
}

/// 直接按 [columns] 打印的终端，作为「本该长什么样」的参照。
xterm.Terminal _native(int columns) =>
    _screen(widths: [columns], repair: false);

/// 找到块并断言它完整：收口在 └、没有被折行。
BannerBlock _intactBlock(xterm.Terminal term, String at) {
  final block = detectBannerBlock(term);
  expect(block, isNotNull, reason: '$at：buffer 里找不到横幅框');
  expect(block!.closed, isTrue, reason: '$at：框没收口在 └：$block');
  expect(block.physical, equals(block.logical),
      reason: '$at：仍有折行（右竖线跑到别人行上）：$block');
  return block;
}

/// 断言块内容与「一开始就按 [columns] 列打印」逐格一致。
void _expectSameAsNative(xterm.Terminal term, int columns, String at) {
  final block = _intactBlock(term, at);
  final rows = _blockText(term, block);
  final frameWidth = displayWidth(rows.first);
  for (var i = 0; i < rows.length; i++) {
    expect(displayWidth(rows[i]), equals(frameWidth),
        reason: '$at：第 $i 行宽 ${displayWidth(rows[i])}，与框宽 $frameWidth 不等：'
            '[${rows[i]}]');
    expect('┐│┤┘'.contains(String.fromCharCode(rows[i].runes.last)), isTrue,
        reason: '$at：第 $i 行末尾不是右框线：[${rows[i]}]');
  }
  final native = _native(columns);
  expect(rows, equals(_blockText(native, _intactBlock(native, '$at 参照'))),
      reason: '$at：结果 ≠ 一开始就按 $columns 列打印的结果');
  // ignore: avoid_print
  print('BANNER_OK at=$at cols=$columns frame=$frameWidth '
      'rows=${rows.length} height=${term.buffer.height}\n${rows.join('\n')}');
}

void main() {
  test('窄屏不修补：框必须真的散（否则下面的判据恒真）', () {
    final broken = _screen(widths: [100, 40], repair: false);
    final block = detectBannerBlock(broken);
    expect(block, isNotNull, reason: '连块都没找到，检测本身有问题');
    expect(block!.physical, greaterThan(block.logical),
        reason: '不修补也没散，这个测试复现不了缺陷：$block');
    // ignore: avoid_print
    print('BANNER_BROKEN physical=${block.physical} logical=${block.logical} '
        'closed=${block.closed} top_row="${_blockText(broken, block).first}"');
  });

  test('分屏切窄后重建：与一开始就按该列数打印逐格一致', () {
    final fixed = _screen(widths: [100, 40], repair: true);
    _expectSameAsNative(fixed, 40, '40 列');
    // 整块屏（含滚动区）逐字符相等：覆盖式修补既不该新增行，也不该吞掉横幅下面
    // 那些行 —— 提示符还在原位由这条判据一并管住。
    final native = _native(40);
    expect(fixed.buffer.getText(), equals(native.buffer.getText()),
        reason: '重建后整块屏与原生 40 列不等');
  });

  test('窄→中→宽逐档变化：每一档都等于该列数原生的框', () {
    for (final widths in [
      [100, 60],
      [100, 40, 60],
      [100, 40, 100],
      [100, 25, 100, 40],
    ]) {
      final term = _screen(widths: widths, repair: true);
      _expectSameAsNative(term, widths.last, '序列 $widths');
    }
  });

  test('列数没变时不动手', () {
    final term = _screen(widths: [100, 100], repair: true);
    final block = _intactBlock(term, '同宽');
    final text = _blockText(term, block);
    // 屏仍是 100 列、框仍是原生宽度：再叫一次必须是 no-op
    expect(rebuildBannerBlock(term, columns: 100, render: _banner), isFalse,
        reason: '无事可做也应该别动屏');
    expect(_blockText(term, block), equals(text));
  });

  test('别人的框不动：未收口的表格边框一律不碰', () {
    final term = xterm.Terminal();
    term.onOutput = (_) {};
    term.resize(60, 24);
    // 形似但不收口：`tree`/`top` 那类表格里出现的 ┌ 开头行
    term.write('┌──┐\r\n│a │\r\n');
    expect(rebuildBannerBlock(term, columns: 30, render: _banner), isFalse,
        reason: '误检了不是横幅的框');
    expect(term.buffer.lines[0].getText(0, 6), startsWith('┌──┐'),
        reason: '误检还改了内容');
  });
}
