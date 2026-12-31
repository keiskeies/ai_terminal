// 建连画面证据：横幅之后，远端登录信息真的排在屏幕上。
//
// connection_banner_render_test.dart 只把横幅喂进渲染器；这里喂的是 SSHService
// connect() 实际推给终端的那串字节（夹具见 support/fake_debian_ssh_server.dart，
// 推的是 Debian 真机那段 motd + Last login）。送达对不对由
// ssh_connect_output_delivery_test.dart 判，这里只判一件事：落成画面之后，
// 人眼能不能按 MobaXterm 那个顺序读出来。
//
// 判据全部来自画面像素 + xterm buffer 行号，没有"我以为文字在哪"：
//  1) 横幅框底、登录信息每一行、末行提示符的行号严格递增 —— 顺序错了就是白屏或倒序；
//  2) 登录信息每一行的最左墨迹与横幅竖框线同列 —— 落在框底后面、或整块右移，都会在这里露馅；
//  3) 对照组不补首行归零，必须能量出右移，否则第 2 条在任何输入下恒真 = 没有判据。
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xterm/xterm.dart' as xterm;
// ignore: implementation_imports
import 'package:xterm/src/ui/render.dart' show RenderTerminal;

import 'package:ai_terminal/core/security/ssh_client_security.dart';
import 'package:ai_terminal/models/host_config.dart';
import 'package:ai_terminal/services/ssh_service.dart';
import 'package:ai_terminal/core/theme.dart';
import 'package:ai_terminal/widgets/terminal_view.dart';

import 'support/fake_debian_ssh_server.dart';

// 证据 PNG 落在系统临时目录。写死开发机路径会让 Linux runner 在
// writeAsBytesSync 处抛 PathNotFoundException —— 断言本身没问题也会红。
final _shotDir = Directory.systemTemp.createTempSync('ai_connect_screen');
final _pngPath = '${_shotDir.path}/connect_screen.png';
final _badPngPath = '${_shotDir.path}/connect_screen_missing_cr.png';
const _shotKey = Key('connect-screen-shot');
const _fontSize = 13.0;
const _family = 'JetBrainsMono';
const _threshold = 60;
const _uname = 'Linux i78750k 6.12.115+deb13.1-amd64';
const _lastLogin = 'Last login: Mon Nov 30 11:28:15 2026 from 192.168.1.10';
const _freeSoftware = 'The programs included with the Debian GNU/Linux system';
const _copyright = 'individual files in /usr/share/doc/*/copyright.';
const _warranty = 'Debian GNU/Linux comes with ABSOLUTELY NO WARRANTY';

final python = findPythonWithParamiko();

Future<void> _loadMonoFont() async {
  final bytes = Uint8List.fromList(
      await File('assets/fonts/JetBrainsMono-Regular.ttf').readAsBytes());
  await ui.loadFontFromList(bytes, fontFamily: _family);
}

bool _lit(Uint8List px, int imgW, int x, int y) {
  final o = (y * imgW + x) << 2;
  return px[o] > _threshold || px[o + 1] > _threshold || px[o + 2] > _threshold;
}

/// buffer 里第一行含 [text] 的行号。
int _rowOf(xterm.Terminal term, String text) {
  for (var y = 0; y < term.buffer.height; y++) {
    final line = term.buffer.lines[y];
    if (line.getText(0, line.length).contains(text)) return y;
  }
  fail('buffer 里找不到含「$text」的行');
}

RenderTerminal? _renderTerminal(WidgetTester tester) {
  for (final element in tester.allElements) {
    if (element is! RenderObjectElement) continue;
    final ro = element.renderObject;
    if (ro is RenderTerminal) return ro;
  }
  return null;
}

/// 第 [row] 行画面上的最左墨迹 x（行像素范围由渲染器自己给）。
///
/// 必须 x 在外、y 在内：反过来（逐像素行找第一处墨）量到的是这一行里最高的那个笔画尖
/// —— 字母高低不同，行首几像素只有某个靠右的字符冒出来，量到的 x 跟行首没关系（实测
/// 同一块补发文字会给出 868/650/179/…，而真正的首列是 3）。
/// 渲染器第 [row] 行顶边在光栅图像里的 y（像素）。
///
/// TerminalView 把 xterm 包进一层文字区内缩（横向 14dp、纵向 10dp），RenderTerminal
/// 的 getOffset 只算到内缩之后，必须经 localToGlobal 加上那层偏移再乘 dpr。
double _frameRowY(RenderTerminal render, double dpr, int row) =>
    render.localToGlobal(render.getOffset(xterm.CellOffset(0, row))).dy * dpr;

int _leftmostInk({
  required _Frame frame,
  required RenderTerminal render,
  required double dpr,
  required int row,
}) {
  final top = _frameRowY(render, dpr, row).round();
  final bottom =
      top + (_frameRowY(render, dpr, 1) - _frameRowY(render, dpr, 0)).round();
  // 上下各缩 2px：相邻行的下划线/竖框线会渗进边界，把最左墨迹拽到别处。
  final from = math.max(0, top + 2);
  final to = math.min(frame.height, bottom - 2);
  for (var x = 0; x < frame.width; x++) {
    for (var y = from; y < to; y++) {
      if (_lit(frame.px, frame.width, x, y)) return x;
    }
  }
  return -1;
}

/// 第 [row] 行最长连续亮像素的起点 x —— 也就是那条横向框线的起笔位置。
///
/// 对照组必须用它而不是 [_leftmostInk]：不补归零列时，顶框那一行左边还留着远端提示符，
/// 「最左墨迹」量到的是提示符首列，正好把要抓的偏移遮掉。
int _ruleRunStart({
  required _Frame frame,
  required RenderTerminal render,
  required double dpr,
  required int row,
}) {
  final top = _frameRowY(render, dpr, row).round();
  final bottom =
      top + (_frameRowY(render, dpr, 1) - _frameRowY(render, dpr, 0)).round();
  var bestY = -1;
  var best = -1;
  for (var y = math.max(0, top); y < math.min(frame.height, bottom); y++) {
    var n = 0;
    for (var x = 0; x < frame.width; x++) {
      if (_lit(frame.px, frame.width, x, y)) n++;
    }
    if (n > best) {
      best = n;
      bestY = y;
    }
  }
  if (bestY < 0) fail('第 $row 行取不到像素行范围');
  var run = 0;
  var bestRun = 0;
  var bestStart = -1;
  var curStart = -1;
  for (var x = 0; x < frame.width; x++) {
    if (_lit(frame.px, frame.width, x, bestY)) {
      if (run == 0) curStart = x;
      run++;
      if (run > bestRun) {
        bestRun = run;
        bestStart = curStart;
      }
    } else {
      run = 0;
    }
  }
  return bestStart;
}

/// 把已经写好内容的终端用应用自己的 TerminalView 光栅化。
Future<_Frame> _rasterize(
  WidgetTester tester,
  xterm.Terminal term, {
  required String pngPath,
}) async {
  tester.view.devicePixelRatio = 2.0;
  tester.view.physicalSize = const Size(1600, 1200);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.view.resetPhysicalSize);

  await tester.pumpWidget(MaterialApp(
    theme: AppTheme.darkTheme,
    home: Scaffold(
      body: SizedBox(
        width: 800,
        height: 600,
        child: RepaintBoundary(
          key: _shotKey,
          child: TerminalView(
            terminal: term,
            fontSize: _fontSize,
            copyOnSelect: true,
            active: true,
            isLocal: false,
          ),
        ),
      ),
    ),
  ));
  await tester.pumpAndSettle();
  await tester.pump();

  final boundary =
      tester.renderObject<RenderRepaintBoundary>(find.byKey(_shotKey));
  final dpr = tester.view.devicePixelRatio;
  final captured = await tester.runAsync(() async {
    final img = await boundary.toImage(pixelRatio: dpr);
    final png = await img.toByteData(format: ui.ImageByteFormat.png);
    final raw = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
    final out = png == null || raw == null
        ? null
        : _Frame(raw.buffer.asUint8List(), img.width, img.height,
            png.buffer.asUint8List());
    img.dispose();
    return out;
  });
  final frame = captured;
  if (frame == null) fail('光栅化没拿到像素数据');
  File(pngPath).writeAsBytesSync(frame.png);
  return frame;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeDebianSshServer server;
  // 真机建连回来的整段字节流，在 setUpAll 里跑完真 I/O 后交给画面断言用。
  String stream = '';

  setUpAll(() async {
    // 字体与 SSH 夹具都必须在 fake async 时钟之外跑完：testWidgets 体内 await
    // Process.start / socket，IO 回调会排进假时钟的微任务队列，只有 pump 才放行，
    // 而测试正文正卡在那个 await 上永远 pump 不到 —— 表现为整条测试 10 分钟超时。
    await _loadMonoFont();
    if (python == null) return;
    server = await FakeDebianSshServer.start(python!);
    SshClientSecurity.verifierOverride = AlwaysTrustSshHostVerifier();
    final ssh = SSHService(HostConfig.create(
      id: 'screen',
      name: 'fixture',
      host: '127.0.0.1',
      port: server.port,
      username: 'tester',
      authType: 'password',
    ));
    try {
      // 与生产一致：先建连再订阅，拿到的是补发缓存里的整段建连输出。
      await ssh
          .connect(password: 'pw', columns: 70)
          .timeout(const Duration(seconds: 25));
      final out = StringBuffer();
      final sub = ssh.output.listen(out.write);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await sub.cancel();
      stream = out.toString();
    } finally {
      ssh.dispose();
      SshClientSecurity.verifierOverride = null;
      await server.stop();
    }
  });

  testWidgets('真机建连流经 TerminalView：横幅在上方，登录信息按序落在画面里',
      (tester) async {
    expect(stream, contains(_lastLogin), reason: '建连流里没有登录信息，画面必然没有');

    // 用真字节流喂真终端：ANSI 由 xterm 自己解释，屏幕状态与被连上那一瞬间一致。
    final term = xterm.Terminal()
      ..onOutput = (_) {}
      ..resize(100, 40);
    term.write(stream);

    final frame = await _rasterize(tester, term, pngPath: _pngPath);
    expect(File(_pngPath).lengthSync(), greaterThan(5000),
        reason: '导出的 PNG 过小，画面大概率是空的');
    final render = _renderTerminal(tester);
    if (render == null) fail('树里没有 RenderTerminal');
    final dpr = tester.view.devicePixelRatio;

    // 1) 顺序：横幅框底 → motd 正文 → Last login → 交回提示符
    final rows = <String, int>{
      '框底': _rowOf(term, '└'),
      'free software': _rowOf(term, _freeSoftware),
      'copyright': _rowOf(term, _copyright),
      'warranty': _rowOf(term, _warranty),
      'uname': _rowOf(term, _uname),
      'last login': _rowOf(term, _lastLogin),
    };
    final seq = [
      rows['框底']!,
      rows['uname']!,
      rows['free software']!,
      rows['copyright']!,
      rows['warranty']!,
      rows['last login']!,
    ];
    for (var i = 1; i < seq.length; i++) {
      expect(seq[i], greaterThan(seq[i - 1]),
          reason: '画面行号不是递增：$rows —— 顺序倒了或整块被清屏吃掉');
    }
    // motd 里 copyright 与 warranty 之间真机是空一行，画面也得留得住
    expect(rows['warranty']! - rows['copyright']!, 2,
        reason: 'copyright → warranty 之间那个空行塌了：$rows');

    // 2) 左边缘：登录信息每行必须从第 0 列起笔。容差取半格（实测一格 15.6px）：字形
    //    本身有左右边距，`L` 和 `T` 的首个亮像素差几像素是正常的，而"整块跟着框底右移"
    //    那种真机故障差的是整整一列，半格卡得住前者也拦得住后者。
    final colPx = (render.getOffset(const xterm.CellOffset(10, 0)).dx -
            render.getOffset(const xterm.CellOffset(9, 0)).dx) *
        dpr;
    final textRows = ['uname', 'free software', 'copyright', 'warranty', 'last login'];
    final lefts = <String, int>{
      for (final k in textRows)
        k: _leftmostInk(frame: frame, render: render, dpr: dpr, row: rows[k]!)
    };
    final frameLeft =
        _leftmostInk(frame: frame, render: render, dpr: dpr, row: rows['框底']!);
    expect(lefts.values.every((x) => x >= 0) && frameLeft >= 0, isTrue,
        reason: '有整行画面是空的：$lefts 框底=$frameLeft');
    final spread = lefts.values.reduce(math.max) - lefts.values.reduce(math.min);
    expect(spread, lessThan(colPx * 0.5),
        reason: '登录信息斜成阶梯了（最左墨迹散布 $spread，一格 ${colPx.toStringAsFixed(1)}）：$lefts');
    for (final e in lefts.entries) {
      expect((e.value - frameLeft).abs(), lessThan(colPx * 0.5),
          reason: '「${e.key}」比横幅框底偏了 ${(e.value - frameLeft).abs()}'
              '（一格 ${colPx.toStringAsFixed(1)}）= 整块跟着框底右移');
    }

    // 3) 对照组：首行不补归零列，必须能量出右移
    const prompt = r'tester@fakebox:~$ ';
    final bad = xterm.Terminal()
      ..onOutput = (_) {}
      ..resize(100, 40);
    bad.write('\x1b[2J\x1b[H');
    bad.write(prompt);
    bad.write(stream.substring(stream.indexOf('┌')));
    final badFrame = await _rasterize(tester, bad, pngPath: _badPngPath);
    final badRender = _renderTerminal(tester);
    if (badRender == null) fail('对照组树里没有 RenderTerminal');
    final badTop = _rowOf(bad, '┌');
    final badMid = _rowOf(bad, '├');
    expect(badTop, equals(_rowOf(bad, prompt)),
        reason: '对照组没把顶框推到提示符那一行，等于没复现歪掉的第一行');
    final badShift = _ruleRunStart(
            frame: badFrame, render: badRender, dpr: dpr, row: badTop) -
        _ruleRunStart(
            frame: badFrame, render: badRender, dpr: dpr, row: badMid);
    expect(badShift, greaterThan(colPx),
        reason: '对照组顶框只右移 $badShift，这条判据抓不到真机那条歪掉的第一行');

    // ignore: avoid_print
    print('CONNECT_SCREEN png=$_pngPath rows=$rows left=$lefts '
        'bad_shift=$badShift col_px=${colPx.toStringAsFixed(2)} '
        'bad_png=$_badPngPath');
  // testWidgets 的 skip 只收 bool，缺依赖直接跳过（夹具就绪性由同目录的送达测试报原因）
  }, skip: python == null);

  testWidgets('补发的登录信息每行都自带归零列，画面不会斜成阶梯', (tester) async {
    // 这一段只判 normalizeLoginPrelude 的产物：把它原样喂进终端后，行数与行首列位
    // 必须和真机一致。裸 \n 只下移不回列首，行一长就把后面每行推歪 —— 这里用画面
    // 反证归一化确实起了作用，而不是只对着字符串断言。
    const rawPrelude = '\r\n$_uname Debian 6.12.115-2 (2026-11-01) x86_64\r\n'
        '$_freeSoftware are free software;\nthe exact distribution terms for each '
        'program are described in the\n$_copyright\n\n$_warranty, to the extent\n'
        'permitted by applicable law.\n$_lastLogin\r\r\n'
        '\x1b[?2004h\x1b]0;tester@fakebox: ~\x07tester@fakebox:~\$ ';

    final normalized = normalizeLoginPrelude(rawPrelude);
    expect(normalized, isNot(contains('\x1b')),
        reason: '转义序列漏进补发块：bash 的旧标题与旧提示符会被画回屏幕');
    expect(normalized, endsWith(_lastLogin));

    final term = xterm.Terminal()
      ..onOutput = (_) {}
      ..resize(100, 40);
    term.write(normalized);
    final frame = await _rasterize(tester, term, pngPath: _pngPath);
    final render = _renderTerminal(tester);
    if (render == null) fail('树里没有 RenderTerminal');
    final dpr = tester.view.devicePixelRatio;

    final first = _rowOf(term, _uname);
    final last = _rowOf(term, _lastLogin);
    expect(last, first + 7, reason: '补发块应是 8 行（含 copyright 后那个空行）');
    // 行号从 buffer 取，不拿 first+i 硬数：真 motd 在 copyright 之后空了一行，
    // 那一行画面全空，硬数会把它当成"最左墨迹找不到"而误判成阶梯。
    final textRows = <int>[];
    for (var y = first; y <= last; y++) {
      if (term.buffer.lines[y].getTrimmedLength() > 0) textRows.add(y);
    }
    expect(textRows.length, 7, reason: '补发块应有 7 行正文，实际 ${textRows.length} 行');
    final lefts = <int>[
      for (final y in textRows)
        _leftmostInk(frame: frame, render: render, dpr: dpr, row: y)
    ];
    expect(lefts.every((x) => x >= 0), isTrue,
        reason: '有整行画面是空的：$lefts（行号 $textRows）');
    // 半格容差，理由同第一个测试：首字母不同，字形自带的左边距就差几像素（实测 1~3px）。
    // 判据要抓的是"裸 \n 只下移不回列首"，那种错位每往下一行右移一整格以上。
    final colPx = (render.getOffset(const xterm.CellOffset(10, 0)).dx -
            render.getOffset(const xterm.CellOffset(9, 0)).dx) *
        dpr;
    expect(lefts.reduce(math.max) - lefts.reduce(math.min), lessThan(colPx * 0.5),
        reason: '补发块斜了：每行最左墨迹落在 $lefts（一格 ${colPx.toStringAsFixed(1)}）');
  });
}

class _Frame {
  _Frame(this.px, this.width, this.height, this.png);

  final Uint8List px;
  final int width;
  final int height;
  final Uint8List png;
}
