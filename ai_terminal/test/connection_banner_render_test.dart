// 连接横幅的像素级证据。
//
// connection_banner_test.dart 证的是列数（写进 xterm buffer 后右框线落在同一列），这
// 里证的是画面：横幅经应用自己的 TerminalView 光栅化成 PNG，再对像素复判。三条判据都
// 不依赖"我以为字在哪"：
//  1) 字体真进了引擎。flutter test 不把 pubspec 的字体灌进引擎，度量默认走 Ahem，而
//     Ahem 也等宽（进给宽度恰等于字号 13），所以「框线字符与 M 同宽」判不出什么。真
//     判据是 JetBrainsMono 进给宽度 = 13×0.6 = 7.8，与 Ahem 的 13.0 分得开；
//  2) 每行最左/最右墨迹的 x 必须完全一致 —— 这就是"两条竖框线笔直、没有哪一行更长"，
//     不需要知道单元格的像素宽度；
//  3) 画面墨迹跨度 / (列数-1) 必须等于渲染器自己的单元格宽度。盒子字符的笔画落在单元格
//     中心，所以顶边墨迹跨度正好是 列数-1 个格；两个独立来源（渲染器的度量 vs 实际画
//     出来的像素）对上，才说明框宽真的是"横幅声明的那个列数"。
import 'dart:convert' show LineSplitter;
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

import 'package:ai_terminal/core/theme.dart';
import 'package:ai_terminal/models/host_config.dart';
import 'package:ai_terminal/services/ssh_service.dart';
import 'package:ai_terminal/utils/banner_rebuild.dart' show detectBannerBlock, rebuildBannerBlock;
import 'package:ai_terminal/utils/connection_banner.dart'
    show displayWidth;
import 'package:ai_terminal/widgets/terminal_view.dart';

// 证据 PNG 落在系统临时目录。写死开发机路径会让 Linux runner 在
// writeAsBytesSync 处抛 PathNotFoundException —— 断言本身没问题也会红。
final _shotDir = Directory.systemTemp.createTempSync('ai_banner_render');
final _outPath = '${_shotDir.path}/banner_render.png';
final _promptOutPath = '${_shotDir.path}/banner_with_prompt.png';
final _noCrOutPath = '${_shotDir.path}/banner_missing_cr.png';
const _shotKey = Key('banner-shot');
const _fontSize = 13.0;
const _family = 'JetBrainsMono';
const _threshold = 60;

/// flutter test 里 rootBundle 没有 pubspec 声明的字体，直接把 ttf 塞进引擎。
Future<void> _loadMonoFont() async {
  final bytes = Uint8List.fromList(
      await File('assets/fonts/JetBrainsMono-Regular.ttf').readAsBytes());
  await ui.loadFontFromList(bytes, fontFamily: _family);
}

double _advance(String ch) {
  final builder = ui.ParagraphBuilder(
      ui.ParagraphStyle(fontSize: _fontSize, fontFamily: _family));
  builder.addText(ch);
  final p = builder.build()..layout(const ui.ParagraphConstraints(width: 1000));
  return p.maxIntrinsicWidth;
}

/// 横幅各行的行号由 xterm buffer 判定，不靠肉眼数像素。
List<int> _frameRows(xterm.Terminal term) {
  final rows = <int>[];
  for (var y = 0; y < term.buffer.height; y++) {
    final line = term.buffer.lines[y];
    if (line.getTrimmedLength() == 0) continue;
    if ('┌│├└'.contains(String.fromCharCode(line.getCodePoint(0)))) rows.add(y);
  }
  return rows;
}

bool _lit(Uint8List px, int imgW, int x, int y) {
  final o = (y * imgW + x) << 2;
  return px[o] > _threshold || px[o + 1] > _threshold || px[o + 2] > _threshold;
}

class _Band {
  _Band(this.start, this.end);

  final int start;
  final int end;
}

/// 按"每行亮像素数"切出文字行。
///
/// 不能按"这行有没有亮像素"切：左右两条竖框线在每一行都有墨，整个框会连成一两条墨带
/// （实测就是 2 条），完全切不出行。文字行的亮像素比行间距里剩下的那点竖线墨多一个数量
/// 级，用峰值的 20% 作阈值刚好分得开。
List<_Band> _textRowBands(Uint8List px, int imgW, int imgH) {
  final profile = <int>[];
  for (var y = 0; y < imgH; y++) {
    var n = 0;
    for (var x = 0; x < imgW; x++) {
      if (_lit(px, imgW, x, y)) n++;
    }
    profile.add(n);
  }
  final peak = profile.reduce((a, b) => a > b ? a : b);
  if (peak == 0) return const [];
  final cut = peak * 0.2;
  final bands = <_Band>[];
  var start = -1;
  for (var y = 0; y < imgH; y++) {
    final isText = profile[y] > cut;
    if (isText && start < 0) start = y;
    if ((!isText || y == imgH - 1) && start >= 0) {
      if (y - start >= 3) bands.add(_Band(start, y));
      start = -1;
    }
  }
  return bands;
}

int _leftmostInk(Uint8List px, int imgW, _Band band) {
  for (var x = 0; x < imgW; x++) {
    for (var y = band.start; y <= band.end; y++) {
      if (_lit(px, imgW, x, y)) return x;
    }
  }
  return -1;
}

int _rightmostInk(Uint8List px, int imgW, int imgH, _Band band) {
  for (var x = imgW - 1; x >= 0; x--) {
    for (var y = band.start; y <= band.end && y < imgH; y++) {
      if (_lit(px, imgW, x, y)) return x;
    }
  }
  return -1;
}

/// buffer 里第一行文本含 [text] 的行号；没有就让测试直接失败。
///
/// 返回非空是为了让调用方拿到行号就能用，不必每处都处理 null —— 找不到行本身已经是
/// 判据失败，没必要再往下走。
int rowOf(xterm.Terminal term, String text) {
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

/// 第 [y] 行最长连续亮像素的起点 x —— 也就是那条横向框线的起笔位置。
int _longestRunStart(Uint8List px, int imgW, int y) {
  var best = 0;
  var bestStart = -1;
  var cur = 0;
  var curStart = -1;
  for (var x = 0; x < imgW; x++) {
    if (_lit(px, imgW, x, y)) {
      if (cur == 0) curStart = x;
      cur++;
      if (cur > best) {
        best = cur;
        bestStart = curStart;
      }
    } else {
      cur = 0;
    }
  }
  return bestStart;
}

/// 渲染器第 [row] 行顶边在光栅图像里的 y（像素）。
///
/// TerminalView 把 xterm 包进一层文字区内缩（横向 14dp 对齐页面内容列、纵向 10dp），
/// RenderTerminal 自己的 getOffset 只算到内缩之后，必须再经 localToGlobal 加上那层
/// 偏移；直接乘 dpr 会整块偏掉一条内缩。RepaintBoundary 在全局原点，图像像素 = 全局 × dpr。
double _frameRowY(RenderTerminal render, double dpr, int row) =>
    render.localToGlobal(render.getOffset(xterm.CellOffset(0, row))).dy * dpr;

/// buffer 第 [row] 行在画面上的横向框线起笔 x。
///
/// 行的像素位置直接取渲染器的 getOffset，不从"墨迹带"推：少了这个耦合，横幅第一行
/// 整体右移时（正是真机的 bug）判定不会跟着错位——那条行按行首字符识别会直接被漏掉。
int _ruleRunStart({
  required _Frame frame,
  required RenderTerminal render,
  required double dpr,
  required int row,
}) {
  final top = _frameRowY(render, dpr, row).round();
  final bottom = top +
      (_frameRowY(render, dpr, 1) - _frameRowY(render, dpr, 0)).round();
  var best = -1;
  var bestY = -1;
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
  if (bestY < 0) fail('第 $row 行取不到像素行范围（top=$top bottom=$bottom）');
  return _longestRunStart(frame.px, frame.width, bestY);
}

/// 把已经写好内容的终端用应用自己的 TerminalView 光栅化。
///
/// 终端由调用方构造并写入，测试才能反过来查 buffer 定位行号；画面与 buffer 是同一份
/// 状态的两种表示，判据才成立。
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
  final frame = await tester.runAsync(() async {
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
  final captured = frame;
  if (captured == null) fail('光栅化没拿到像素数据');
  File(pngPath).writeAsBytesSync(captured.png);
  return captured;
}

/// 只负责把当前树里的 RepaintBoundary 转成像素，不重建 widget。
///
/// [connection_banner_render_test] 的缩窄用例必须沿用同一棵已经布局过的树，若像
/// [_rasterize] 那样重新 pumpWidget 就又触发一次布局，测不到「改窄后」的状态。
Future<_Frame> _capture(WidgetTester tester, String pngPath) async {
  final boundary =
      tester.renderObject<RenderRepaintBoundary>(find.byKey(_shotKey));
  final dpr = tester.view.devicePixelRatio;
  final frame = await tester.runAsync(() async {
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
  final captured = frame;
  if (captured == null) fail('光栅化没拿到像素数据');
  File(pngPath).writeAsBytesSync(captured.png);
  return captured;
}

void main() {
  // 字体必须在 fake async 时钟之外加载：loadFontFromList 走真 I/O，在 testWidgets 的
  // FakeAsync 里永不完成（首版就卡死在这，toImage/toByteData 同理要用 runAsync）。
  setUpAll(() async {
    await _loadMonoFont();
    final adv = _advance('M');
    expect(adv, lessThan(_fontSize),
        reason: 'JetBrainsMono 没进引擎：进给宽度=字号说明量的还是 Ahem，这张图不算数');
    for (final ch in ['┌', '─', '│', '└', '✓', '✗', '⮞', ':']) {
      expect(_advance(ch), closeTo(adv, 0.01),
          reason: '$ch 的字宽和拉丁不等，说明它走了回退字体');
    }
  });

  testWidgets('横幅经真实 TerminalView 光栅化：竖框线笔直且与渲染器度量一致',
      (tester) async {
    final banner = SSHService.bannerFor(
      config: HostConfig.create(
        id: 'h1',
        name: '演示',
        host: '47.92.122.159',
        username: 'root',
        authType: 'password',
      ),
      appVersion: '1.5.5',
      osInfo: 'Linux 5.10.134 (Alibaba Cloud Linux 3)',
      shellKind: RemoteShellKind.posix,
      serverVersion: 'SSH-2.0-OpenSSH_8.0',
      columns: 100,
    );
    // 框宽由横幅自己声明：ConnectionBanner 把 columns 夹在 [20, 76]，判据必须是"横幅
    // 说要占几列，画面就正好占几列"，不能在测试里写死一个数。
    final frameCols =
        displayWidth(LineSplitter.split(banner).first.replaceAll('\r', ''));

    final term = xterm.Terminal();
    term.onOutput = (_) {};
    term.write(banner);

    final captured =
        await _rasterize(tester, term, pngPath: _outPath);
    expect(File(_outPath).lengthSync(), greaterThan(5000),
        reason: '导出的 PNG 过小，画面大概率是空的');

    expect(term.viewWidth, greaterThanOrEqualTo(frameCols),
        reason: '视口 ${term.viewWidth} 列放不下 $frameCols 列的横幅，换行会掩盖对齐问题');

    final render = _renderTerminal(tester);
    if (render == null) fail('树里没有 RenderTerminal，拿不到渲染器自己的单元格度量');
    final dpr = tester.view.devicePixelRatio;

    final px = captured.px;
    final imgW = captured.width;
    final imgH = captured.height;
    final rows = _frameRows(term);
    expect(rows.length, greaterThan(4), reason: 'buffer 里没识别出横幅的框线行');

    // 渲染器自己的度量：cellPx/linePx 从 getOffset 取差值，含 padding 与滚动偏移，是唯一
    // 权威的"列/行 → 像素"来源。画面判据要和它对得上，才算"框宽 = 横幅声明的列数"。
    final cellPx = render.getOffset(const xterm.CellOffset(10, 0)).dx -
        render.getOffset(const xterm.CellOffset(9, 0)).dx;
    final linePx = render.getOffset(const xterm.CellOffset(0, 1)).dy -
        render.getOffset(const xterm.CellOffset(0, 0)).dy;
    final colPx = cellPx * dpr;
    final rowPx = linePx * dpr;

    // 墨迹带只用来定顶边。按密度切只能切出文字行（纯空格行和框线行密度不够），所以条数
    // 少于横幅行数；行数与行高的对应交给下面的高度判据，不拿它当行数用。
    final bands = _textRowBands(px, imgW, imgH);
    expect(bands.length, greaterThan(2),
        reason: '只切出 ${bands.length} 条墨带：竖框线会把整个框连起来，切行必须按密度阈值');
    final frameTopPx = bands.first.start;
    final frameBottomPx = bands.last.end;
    expect(frameBottomPx - frameTopPx,
        closeTo((rows.length - 1) * rowPx, rowPx),
        reason: '首末墨带跨 ${frameBottomPx - frameTopPx}，与 ${rows.length - 1} 个行距 × '
            '${rowPx.toStringAsFixed(1)} 对不上（多/少一行都会露馅）');

    // 最硬的一条判据：每一行的最左/最右墨迹 x 必须完全一致 —— 两条竖框线笔直，没有任何
    // 一行比别的行长。行的像素范围用"墨迹顶边 + 行距 × 行号"推，行距本身已由上面的高度
    // 判据校验过（419 vs 416），所以不必再依赖 localToGlobal 那套偏移换算。
    final lefts = <int>[];
    final rights = <int>[];
    for (final y in rows) {
      final top = (frameTopPx + (y - rows.first) * rowPx).round();
      // 上下各缩 2px 避开相邻行；末行还要夹在墨迹底边以内 —— 光标就在框下面那一行的第 0
      // 列，是个实心块，放它进来会把"最左墨迹"拽到 x=0，看着像左框线歪了。
      final band = _Band(math.max(frameTopPx, top + 2),
          math.min(frameBottomPx, (top + rowPx).round() - 2));
      lefts.add(_leftmostInk(px, imgW, band));
      rights.add(_rightmostInk(px, imgW, imgH, band));
    }
    expect(lefts.every((x) => x >= 0), isTrue,
        reason: '有整行画面是空的（左侧）：$lefts');
    expect(rights.every((x) => x >= 0), isTrue,
        reason: '有整行画面是空的（右侧）：$rights');
    final leftMin = lefts.reduce(math.min);
    final leftMax = lefts.reduce(math.max);
    final rightMin = rights.reduce(math.min);
    final rightMax = rights.reduce(math.max);
    expect(leftMax - leftMin, lessThanOrEqualTo(2),
        reason: '左框线不直：${rows.length} 行最左墨迹落在 $lefts');
    expect(rightMax - rightMin, lessThanOrEqualTo(2),
        reason: '右框线不直：${rows.length} 行最右墨迹落在 $rights');

    // 盒子字符的笔画落在单元格中心，所以顶边墨迹跨度 = (列数-1) 个格。两个独立来源（渲染器
    // 度量 vs 实际画出来的像素）对上，才说明框宽真是横幅声明的那个列数。容差取 3/4 格：
    // 差一列（15.6px）一定落在容差外，笔画宽度和亚像素取整（实测差 3px）落在容差内。
    final spanPx = rightMax - leftMin;
    expect(spanPx, closeTo((frameCols - 1) * colPx, colPx * 0.75),
        reason: '墨迹跨度 $spanPx 与 ${frameCols - 1} 列 × ${colPx.toStringAsFixed(2)} 不符');

    // ignore: avoid_print
    print('BANNER_PNG=$_outPath rows=${rows.length} img=${imgW}x$imgH '
        'cols=$frameCols bands=${bands.length} cell_px=${colPx.toStringAsFixed(2)} '
        'row_px=${rowPx.toStringAsFixed(2)} ink_h=${frameBottomPx - frameTopPx} '
        'expect_h=${((rows.length - 1) * rowPx).toStringAsFixed(0)} '
        'left=$leftMin..$leftMax right=$rightMin..$rightMax span=$spanPx '
        'expect_span=${((frameCols - 1) * colPx).toStringAsFixed(0)}');
  });

  // 真机报告：横幅第一行整行右移，框体内部照旧对齐。上面那条判据看不出来——它按
  // "行首是框线字符"从 buffer 挑行，第一行被推到第 15 列后就不再是行首框线，于是被
  // 安静地跳过。这里改成：先按 buffer 找到每一行，再只看横向框线的起笔 x 是否一致，
  // 且单独把横幅第一行拉出来比对（它正是出问题的那一行）。
  testWidgets('清屏后 bash 补打提示符时，横幅顶边与其余横线起笔在同一像素列',
      (tester) async {
    const prompt = r'cjm@i78750k:~$ ';
    final banner = SSHService.bannerFor(
      config: HostConfig.create(
        id: 'h1',
        name: '演示',
        host: '192.168.1.5',
        username: 'cjm',
        authType: 'password',
      ),
      appVersion: '1.5.5',
      osInfo: 'Linux x86_64',
      shellKind: RemoteShellKind.posix,
      serverVersion: 'SSH-2.0-OpenSSH_10.0p2',
      columns: 70,
    );

    xterm.Terminal build({required bool withCr}) {
      final t = xterm.Terminal();
      t.onOutput = (_) {};
      // 先固定尺寸再写入：默认 80 列会把「提示符 + 横幅」那行挤到换行，对照组就变成
      // 在验证换行而不是验证列位。
      t.resize(100, 40);
      // 与 ssh_service 建连尾部逐字对应：init 末尾的 printf 清屏 → bash 补提示符 → 横幅
      t.write('\x1b[2J\x1b[H');
      t.write(prompt);
      t.write(withCr ? '\r\n$banner' : banner);
      return t;
    }

    final term = build(withCr: true);
    final captured =
        await _rasterize(tester, term, pngPath: _promptOutPath);
    final render = _renderTerminal(tester);
    if (render == null) fail('树里没有 RenderTerminal');
    final dpr = tester.view.devicePixelRatio;

    final topRow = rowOf(term, '┌');
    final midRow = rowOf(term, '├');
    final botRow = rowOf(term, '└');
    final promptRow = rowOf(term, prompt);
    expect(topRow, lessThan(midRow), reason: '行号定位反了');
    expect(topRow, greaterThan(promptRow),
        reason: '横幅必须落在提示符那一行之后');

    final starts = <String, int>{
      'top': _ruleRunStart(frame: captured, render: render, dpr: dpr, row: topRow),
      'mid': _ruleRunStart(frame: captured, render: render, dpr: dpr, row: midRow),
      'bot': _ruleRunStart(frame: captured, render: render, dpr: dpr, row: botRow),
    };
    final vals = starts.values.toList();
    // 三条横线取自同一渲染器的同一列偏移，本来就该是同一个整数；只留 1px 给行像素
    // 边界的四舍五入。真机的偏移是 15 列（实测 234px），任何缩水的判据都拦不住它。
    expect(vals.reduce(math.max) - vals.reduce(math.min), lessThanOrEqualTo(1),
        reason: '顶边与其余横线起笔不齐：$starts —— 这就是真机那条歪掉的第一行');

    // 对照：不补归零列，必须能量出右移。判据若在任何输入下都恒真，等于没有判据。
    final badTerm = build(withCr: false);
    final badFrame =
        await _rasterize(tester, badTerm, pngPath: _noCrOutPath);
    final badRender = _renderTerminal(tester);
    if (badRender == null) fail('对照组树里没有 RenderTerminal');
    final badTop = rowOf(badTerm, '┌');
    final badMid = rowOf(badTerm, '├');
    expect(badTop, equals(rowOf(badTerm, prompt)),
        reason: r'不补 \r 时顶框应与提示符同行，否则对照组没复现真机场景');
    final badStart =
        _ruleRunStart(frame: badFrame, render: badRender, dpr: dpr, row: badTop);
    final badMidStart =
        _ruleRunStart(frame: badFrame, render: badRender, dpr: dpr, row: badMid);
    final colPx = (badRender.getOffset(const xterm.CellOffset(10, 0)).dx -
            badRender.getOffset(const xterm.CellOffset(9, 0)).dx) *
        dpr;
    expect(badStart - badMidStart, greaterThan(colPx),
        reason: '对照组顶边相对横线只偏移 ${badStart - badMidStart}，抓不到真机那条歪掉的第一行');

    // ignore: avoid_print
    print('BANNER_ALIGN good top=${starts['top']} mid=${starts['mid']} '
        'bot=${starts['bot']} | no_cr top=$badStart mid=$badMidStart '
        'col_px=${colPx.toStringAsFixed(2)} png=$_promptOutPath '
        'bad_png=$_noCrOutPath');
  });

  // 分屏把屏切窄后的画面。上面几条都是「先按目标列数写好再画」，这一条走的是真实缩窄：
  // 尺寸变化由 RenderTerminal.performLayout 发起（render.dart:208 → :347 调
  // Terminal.resize），onResize 因此在 performLayout 里被回调 —— 正是横幅重画唯一的落点，
  // 也正是 Flutter 唯一会拦「render object 在自己的 performLayout 里把自己弄脏」的时机。
  // 用 pumpWidget 改宽度而不是直接 term.resize：前者必须穿过布局，后者绕开了要证的东西。
  testWidgets('分屏切窄后横幅按新列数重画：穿过 performLayout 且不炸、框不散',
      (tester) async {
    const wideBox = Key('banner-box-wide');
    const narrowBox = Key('banner-box-narrow');
    final splitPng = '${_shotDir.path}/banner_split_rebuild.png';
    tester.view.devicePixelRatio = 2.0;
    tester.view.physicalSize = const Size(1700, 1300);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final banner = SSHService.bannerFor(
      config: HostConfig.create(
        id: 'h1',
        name: '演示',
        host: '192.168.1.5',
        username: 'cjm',
        authType: 'password',
      ),
      appVersion: '1.5.5',
      osInfo: 'Linux x86_64',
      shellKind: RemoteShellKind.posix,
      serverVersion: 'SSH-2.0-OpenSSH_10.0p2',
      columns: 100,
    );
    // 重画所需的 render 必须与建连时同源：同一份内容、只换列数。这里直接用横幅的入参
    // 重算，等价于 ssh_service 里那个 bannerForColumns 闭包。
    String bannerAt(int columns) => SSHService.bannerFor(
          config: HostConfig.create(
            id: 'h1',
            name: '演示',
            host: '192.168.1.5',
            username: 'cjm',
            authType: 'password',
          ),
          appVersion: '1.5.5',
          osInfo: 'Linux x86_64',
          shellKind: RemoteShellKind.posix,
          serverVersion: 'SSH-2.0-OpenSSH_10.0p2',
          columns: columns,
        );

    final term = xterm.Terminal();
    term.onOutput = (_) {};
    term.write(banner);

    Widget screen(Key key, double w, Widget child) => MaterialApp(
          theme: AppTheme.darkTheme,
          home: Scaffold(
            body: SizedBox(key: key, width: w, height: 600, child: child),
          ),
        );

    final view = RepaintBoundary(
        key: _shotKey,
        child: TerminalView(
          terminal: term,
          fontSize: _fontSize,
          copyOnSelect: true,
          active: true,
          isLocal: false,
        ));

    Widget bare(xterm.Terminal t) => TerminalView(
          terminal: t,
          fontSize: _fontSize,
          copyOnSelect: true,
          active: true,
          isLocal: false,
        );

    await tester.pumpWidget(screen(wideBox, 800, view));
    await tester.pumpAndSettle();
    final wideCols = term.viewWidth;

    // 先立「不做重画就会散」的对照 —— 同一条真实缩窄路径，只是不挂 onResize 修复。
    // 这一步在挂修复之前跑，因为 buffer 会被原地改写，改完就回不去了。
    final termNoFix = xterm.Terminal();
    termNoFix.onOutput = (_) {};
    termNoFix.write(banner);
    await tester.pumpWidget(
        screen(wideBox, 800, bare(termNoFix)));
    await tester.pumpAndSettle();
    await tester.pumpWidget(
        screen(narrowBox, 240, bare(termNoFix)));
    await tester.pumpAndSettle();
    final broken = detectBannerBlock(termNoFix);
    expect(broken, isNotNull);
    expect(broken!.physical, greaterThan(broken.logical),
        reason: '不修复却没散：缩窄路径没触发 reflow，主用例的判据将失去意义');

    // 与页面接线一致：onResize 里赶在 reflow 前重画那一块
    term.onResize = (w, h, _, __) => rebuildBannerBlock(term,
        columns: w, render: bannerAt);

    await tester.pumpWidget(screen(narrowBox, 240, view));
    await tester.pumpAndSettle();

    // 1) 布局自己把终端切窄了（不是我们手动 resize 的），且确实比原来窄
    expect(term.viewWidth, lessThan(wideCols),
        reason: '宽度从 $wideCols 到 ${term.viewWidth}：SizedBox 改窄没传达到终端列数');

    // 2) buffer 里那块框完整：收口在 └，且没有被 reflow 拆行
    final block = detectBannerBlock(term);
    if (block == null) fail('切窄后 buffer 里找不到横幅框');
    expect(block.closed, isTrue, reason: '框没收口在 └');
    expect(block.physical, equals(block.logical),
        reason: '框被 reflow 拆行：物理 ${block.physical} 行 / 逻辑 ${block.logical} 行');

    // 3) 每一行的右端落在同一列，且那一列 ≤ 当前屏宽（右竖线没掉到下一行）
    final bufRows = _frameRows(term);
    final widths = bufRows
        .map((y) => term.buffer.lines[y].getTrimmedLength())
        .toList();
    expect(widths.reduce(math.min), equals(widths.reduce(math.max)),
        reason: '各行宽度不齐 —— 右竖线跑掉了：$widths');
    expect(widths.first, lessThanOrEqualTo(term.viewWidth),
        reason: '框宽 ${widths.first} 超过可视 ${term.viewWidth} 列，还会被拆');

    // 4) 画面：左右两条竖框线各自笔直，跨度等于框宽
    final captured = await _capture(tester, splitPng);
    final render2 = _renderTerminal(tester);
    if (render2 == null) fail('树里没有 RenderTerminal');
    final dpr = tester.view.devicePixelRatio;
    final px = captured.px;
    final imgW = captured.width;
    final imgH = captured.height;
    final cellPx = (render2.getOffset(const xterm.CellOffset(10, 0)).dx -
            render2.getOffset(const xterm.CellOffset(9, 0)).dx) *
        dpr;
    final linePx = (render2.getOffset(const xterm.CellOffset(0, 1)).dy -
            render2.getOffset(const xterm.CellOffset(0, 0)).dy) *
        dpr;
    final bands = _textRowBands(px, imgW, imgH);
    expect(bands.length, greaterThan(2), reason: '画面没切出文字行');
    final topPx = bands.first.start;
    final botPx = bands.last.end;
    final lefts = <int>[];
    final rights = <int>[];
    for (final y in bufRows) {
      final top = (topPx + (y - bufRows.first) * linePx).round();
      final band = _Band(math.max(topPx, top + 2),
          math.min(botPx, (top + linePx).round() - 2));
      lefts.add(_leftmostInk(px, imgW, band));
      rights.add(_rightmostInk(px, imgW, imgH, band));
    }
    expect(lefts.every((x) => x >= 0 && rights.every((x) => x >= 0)), isTrue,
        reason: '有整行是空的：$lefts / $rights');
    final leftMin = lefts.reduce(math.min);
    final rightMax = rights.reduce(math.max);
    expect(lefts.reduce(math.max) - leftMin, lessThanOrEqualTo(2),
        reason: '左框线不直：$lefts');
    expect(rights.reduce(math.max) - rights.reduce(math.min),
        lessThanOrEqualTo(2),
        reason: '右框线不直（正是要修的形态）：$rights');
    expect(rightMax - leftMin, closeTo((widths.first - 1) * cellPx, cellPx * 0.75),
        reason: '墨迹跨度 ${rightMax - leftMin} 与 ${widths.first - 1} 列 × '
            '${cellPx.toStringAsFixed(2)} 不符');
    expect(rightMax, lessThan(imgW),
        reason: '右框线贴在画面之外：$rightMax / $imgW');

    // ignore: avoid_print
    print('BANNER_SPLIT wide_cols=$wideCols narrow_cols=${term.viewWidth} '
        'frame_cols=${widths.first} rows=${bufRows.length} '
        'left=$leftMin..${lefts.reduce(math.max)} '
        'right=${rights.reduce(math.min)}..$rightMax cell_px=${cellPx.toStringAsFixed(2)} '
        'img=${imgW}x$imgH png=$splitPng');
  });
}

/// 光栅化结果：脱离 FakeAsync 才能拿到像素，画面另存 PNG 供人眼复核。
class _Frame {
  _Frame(this.px, this.width, this.height, this.png);

  final Uint8List px;
  final int width;
  final int height;
  final Uint8List png;
}
