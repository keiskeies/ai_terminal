import 'dart:convert' show LineSplitter;

import 'package:flutter_test/flutter_test.dart';
import 'package:xterm/xterm.dart' as xterm;

import 'package:ai_terminal/models/host_config.dart';
import 'package:ai_terminal/services/ssh_service.dart';
import 'package:ai_terminal/utils/connection_banner.dart';

/// 横幅对齐依据是显示宽度（终端按 wcwidth 推进光标），不是 String.length：
/// 一个汉字占 2 列，按字符数补空格会让框线逐行错位。
HostConfig _host({String? jumpHost, String name = 'prod-web'}) =>
    HostConfig.create(
      id: 'h1',
      name: name,
      host: '47.92.122.159',
      username: 'root',
      authType: 'privateKey',
      jumpHost: jumpHost,
    );

String _banner({
  int columns = 80,
  String? jumpHost,
  String osInfo = 'Linux 5.15.0 (Ubuntu 22.04)',
  String name = 'prod-web',
}) =>
    SSHService.bannerFor(
      config: _host(jumpHost: jumpHost, name: name),
      appVersion: '1.5.5',
      osInfo: osInfo,
      shellKind: RemoteShellKind.posix,
      serverVersion: 'SSH-2.0-OpenSSH_8.9p1',
      columns: columns,
    );

List<String> _lines(String banner) => LineSplitter.split(banner).toList();

const _frameLeft = ['┌', '│', '├', '└'];
const _frameRight = ['┐', '│', '┤', '┘'];

/// 每行的框线都必须落在同一列上。
void expectAligned(String banner) {
  final lines = _lines(banner);
  expect(lines.length, greaterThan(4));
  final widths = lines.map(displayWidth).toSet();
  expect(widths, hasLength(1), reason: '框线逐行错位: $widths\n$banner');
  for (final line in lines) {
    expect(_frameLeft.any(line.startsWith), isTrue,
        reason: '行首不是框线: $line');
    expect(_frameRight.any(line.endsWith), isTrue,
        reason: '行尾不是框线: $line');
  }
}

void main() {
  group('显示宽度', () {
    test('控制符与组合字符 0 列，东亚宽字符 2 列', () {
      expect(displayWidth('abc'), 3);
      expect(displayWidth('服务器'), 6);
      expect(displayWidth('\u001b[2J'), 3);
      expect(displayWidth('a̐'), 1);
      expect(displayWidth('✓✗⮞─'), 4);
    });

    test('截断按列数留尾，超出一列用省略号收尾', () {
      expect(truncateToWidth('abcdef', 6), 'abcdef');
      expect(truncateToWidth('abcdef', 4), 'abc…');
      expect(displayWidth(truncateToWidth('服务器负载', 5)), 5);
      expect(truncateToWidth('abc', 0), '');
    });
  });

  group('登录横幅', () {
    test('默认列数下框线齐平且带上版本/主机/取值', () {
      final b = _banner();
      expectAligned(b);
      expect(b, contains('AI Terminal v1.5.5'));
      expect(b, contains('prod-web'));
      expect(b, contains('SSH session to root@47.92.122.159:22'));
      expect(b, contains('SSH-2.0-OpenSSH_8.9p1'));
      expect(b, contains('Linux 5.15.0'));
      expect(b, contains('private key'));
      expect(displayWidth(_lines(b).first), 76);
    });

    test('能力行照 MobaXterm 口径给出 ✓ / ✗，冒号列对齐', () {
      final b = _banner();
      expect(b, contains('Direct SSH     : ✓'));
      expect(b, contains('SSH compression: ✗'));
      expect(b, contains('X11-forwarding : ✗'));
      expect(b, isNot(contains('Jump host')), reason: '没配跳板机就不该出现');
    });

    test('跳板机连接才出现 Jump host 行，Direct SSH 转为 ✗', () {
      final b = _banner(jumpHost: '10.0.0.1');
      expectAligned(b);
      expect(b, contains('Jump host'));
      expect(b, contains('10.0.0.1'));
      expect(b, contains('Direct SSH     : ✗'));
    });

    test('窄终端按终端列数收窄，不溢出', () {
      final b = _banner(columns: 60);
      expectAligned(b);
      expect(displayWidth(_lines(b).first), 60);
    });

    test('极窄终端夹到最小宽度，取值截断而不是换行', () {
      final b = _banner(columns: 12);
      expectAligned(b);
      expect(displayWidth(_lines(b).first), 20);
    });

    test('中文主机名不撑破边框', () {
      final b = _banner(name: '生产环境-web01-华东机房');
      expectAligned(b);
      expect(b, contains('生产环境-web01-华东机房'));
    });

    test('超长取值截断收尾，不换行', () {
      final b = _banner(
          osInfo: 'Linux 5.15.0-generic #23-Ubuntu SMP Thu Jun 29 22:02:01 '
              'UTC 2026 x86_64 x86_64 x86_64 GNU/Linux');
      expectAligned(b);
      expect(b, contains('…'));
    });

    test('拿不到的信息整行消失，而不是打一行空值', () {
      final b = SSHService.bannerFor(
        config: _host(),
        appVersion: '',
        osInfo: '',
        shellKind: RemoteShellKind.posix,
        serverVersion: null,
      );
      expectAligned(b);
      expect(b, contains('AI Terminal'));
      expect(b, isNot(contains('AI Terminal v')));
      expect(b, isNot(contains('Server')));
    });

    test('cmd 与 PowerShell 分别按实际 shell 标注', () {
      String shellLabel(RemoteShellKind kind) => SSHService.bannerFor(
            config: _host(),
            appVersion: '1.5.5',
            osInfo: '',
            shellKind: kind,
          );

      expect(shellLabel(RemoteShellKind.posix), contains('POSIX shell'));
      expect(shellLabel(RemoteShellKind.cmd), contains('cmd.exe'));
      expect(shellLabel(RemoteShellKind.powerShell), contains('PowerShell'));
    });

    // 真机现象：顶框跟着远端提示符右移了一截，框体内部照旧对齐，所以只有第一行是歪的。
    // 上面所有判据都只看横幅自身那段字符串，看不到这件事——偏移发生在拼接点之前。
    // 这里把 connect 尾部真正写进 PTY 的字节流原样重建：清屏 → bash 补打的提示符 →
    // 横幅。判定用 xterm 自己的 buffer，即渲染器实际落笔的单元格列号。
    test('清屏后 bash 补打提示符时，顶框仍从第 0 列起', () {
      const prompt = r'cjm@i78750k:~$ ';
      final banner = _banner(columns: 70);
      final term = xterm.Terminal();
      term.onOutput = (_) {};
      term.resize(80, 40);
      term.write('\x1b[2J\x1b[H');
      term.write(prompt);
      // 与 ssh_service 的 splice 一致：横幅自带 \r\n 行尾，但行首那一记 \r 由调用方补
      term.write('\r\n$banner');

      final cols = displayWidth(_lines(banner).first);
      final promptRow = _rowOf(term, prompt);
      final topRow = _rowOf(term, '┌');
      expect(promptRow, isNotNull, reason: '提示符没进 buffer，夹具本身没重建出来');
      expect(topRow, isNotNull, reason: '顶框没进 buffer');
      final top = topRow!;
      expect(top, greaterThan(promptRow!),
          reason: '横幅必须落在提示符之后，而不是覆在同一行');

      // 顶框歪 = 只有这一行不从第 0 列起，所以单看它才有区分度
      expect(term.buffer.lines[top].getCodePoint(0), '┌'.runes.first,
          reason: '顶框没从第 0 列起 = 横幅前少了一次归零列');
      for (var y = top; y < top + _lines(banner).length; y++) {
        final line = term.buffer.lines[y];
        expect(_frameLeft.map(_cp), contains(line.getCodePoint(0)),
            reason: '第 $y 行不从第 0 列起：${line.getText(0, line.length)}');
        expect(_frameRight.map(_cp), contains(line.getCodePoint(cols - 1)),
            reason: '第 $y 行的右框线不在第 $cols 列');
      }
    });

    test('少了归零列时顶框确实会右移（保证上一条判据不是空转）', () {
      const prompt = r'cjm@i78750k:~$ ';
      final banner = _banner(columns: 70);
      final term = xterm.Terminal();
      term.onOutput = (_) {};
      term.resize(80, 40);
      term.write('\x1b[2J\x1b[H');
      term.write(prompt);
      term.write(banner);

      final topRow = _rowOf(term, '┌');
      expect(topRow, isNotNull);
      final top = topRow!;
      expect(term.buffer.lines[top].getCodePoint(0), isNot('┌'.runes.first),
          reason: r'不补 \r 也判不出偏移，说明这条对照用例没有复现真机的场景');
      expect(_colOf(term, top, '┌'), prompt.length,
          reason: '顶框应当正好停在提示符末尾那一列');
    });

    // 上面按 displayWidth 判定，依据是我自己写的宽度表；这里换成 xterm 自己的
    // buffer：真写进去，按渲染器实际推进的单元格列数复判。两套宽度表若不一致
    // （例如 ✓ ✗ ⮞ 在 xterm 里其实是 2 列），只有这条会失败。
    test('按 xterm 渲染器的单元格列数复判：右框线落在同一列', () {
      for (final e in {
        '默认': _banner(),
        '窄终端': _banner(columns: 60),
        '中文主机名': _banner(name: '生产环境-web01-华东机房'),
        '跳板机': _banner(jumpHost: 'jump.internal'),
      }.entries) {
        final expected = displayWidth(_lines(e.value).first);
        // 终端比横幅更宽，避免自动换行掩盖真正的列数判定
        final term = xterm.Terminal();
        term.onOutput = (_) {};
        term.resize(100, 40);
        term.write(e.value);

        final observed = <int>{};
        for (var i = 0; i < term.buffer.height; i++) {
          final line = term.buffer.lines[i];
          final text = line.getText(0, line.length);
          if (!_frameLeft.any(text.startsWith)) continue;
          // getTrimmedLength 会把「最后一个有内容的单元格」换算成列数：宽字符
          // 占 2 列时不会漏掉第二列，正是终端推进到的那一列
          observed.add(line.getTrimmedLength());
          expect(_frameRight.map(_cp), contains(line.getCodePoint(expected - 1)),
              reason: '${e.key} 第 $i 行的右框线不在第 $expected 列：$text');
        }
        expect(observed, {expected},
            reason: '${e.key}：渲染器认定的列数与 displayWidth 不一致');
      }
    });
  });
}

int _cp(String ch) => ch.runes.first;

/// buffer 里第一行含 [text] 的行号，找不到返回 null。
int? _rowOf(xterm.Terminal term, String text) {
  for (var y = 0; y < term.buffer.height; y++) {
    final line = term.buffer.lines[y];
    if (line.getText(0, line.length).contains(text)) return y;
  }
  return null;
}

/// [ch] 在 buffer 第 [row] 行的单元格列号。
int? _colOf(xterm.Terminal term, int row, String ch) {
  final line = term.buffer.lines[row];
  final cp = ch.runes.first;
  for (var x = 0; x < line.length; x++) {
    if (line.getCodePoint(x) == cp) return x;
  }
  return null;
}
