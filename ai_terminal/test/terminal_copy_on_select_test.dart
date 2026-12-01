// 选中即复制（终端「拖选后自动写剪贴板」）。
//
// 判据只看剪贴板真实写入的次数与内容：
// - 开关默认关。vim 选区那批用例靠「拖选后右键复制只写 1 次」判定，自动复制一开
//   就会全部翻倍，所以默认值必须由用例钉住；
// - 开启后拖选扩选的每一次 notify 只能落成 1 次写入（150 ms 合并一拍）；
// - 空白选区不写，否则点一下就清空用户原有剪贴板；
// - 关掉开关后在途的那次判定要作废；视图销毁后监听必须摘掉；
// - Alt+左键只切换选区模式，不能把「同坐标换模式」当成一次新复制。
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart'
    show HardwareKeyboard, LogicalKeyboardKey, MethodCall, SystemChannels;
import 'package:flutter_test/flutter_test.dart';
import 'package:xterm/xterm.dart' as xterm;

import 'package:ai_terminal/core/theme.dart';
import 'package:ai_terminal/widgets/terminal_view.dart';

const dragStart = Offset(100, 110);
const dragEndY = 300.0;

/// 20 行可辨识文本，拖选落在其中
Future<xterm.Terminal> pumpScreen(
  WidgetTester tester, {
  bool copyOnSelect = false,
}) async {
  final term = xterm.Terminal();
  term.onOutput = (_) {};
  term.write(
      List.generate(20, (i) => 'line ${i + 1} ---- copied-text ----\r\n').join());
  await tester.pumpWidget(MaterialApp(
    theme: AppTheme.darkTheme,
    home: Scaffold(
      body: SizedBox(
        width: 800,
        height: 600,
        child: TerminalView(terminal: term, copyOnSelect: copyOnSelect),
      ),
    ),
  ));
  await tester.pumpAndSettle();
  return term;
}

/// 捕获写入系统剪贴板的文本
List<String> captureClipboard(WidgetTester tester) {
  final writes = <String>[];
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    SystemChannels.platform,
    (MethodCall call) async {
      if (call.method == 'Clipboard.setData') {
        writes.add(((call.arguments as Map)['text'] ?? '') as String);
      }
      return null;
    },
  );
  return writes;
}

/// 按下并逐格向下扩选。手势由调用方负责抬起。
Future<TestGesture> beginDrag(WidgetTester tester) async {
  final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
  await gesture.addPointer(location: dragStart);
  await gesture.down(dragStart);
  await tester.pump();
  for (var y = dragStart.dy + 10; y <= dragEndY; y += 10) {
    await gesture.moveTo(Offset(dragStart.dx, y));
    await tester.pump();
  }
  return gesture;
}

Future<void> endDrag(WidgetTester tester, TestGesture gesture) async {
  await gesture.up();
  await tester.pump();
  await gesture.removePointer();
  // 跨过 150 ms 的合并窗口
  await tester.pump(const Duration(milliseconds: 300));
}

void main() {
  testWidgets('默认关闭：拖选不写剪贴板', (tester) async {
    await pumpScreen(tester);
    final clip = captureClipboard(tester);

    final gesture = await beginDrag(tester);
    await endDrag(tester, gesture);

    expect(clip, isEmpty);
  });

  testWidgets('开启后拖选即复制，扩选过程只写一次', (tester) async {
    await pumpScreen(tester, copyOnSelect: true);
    final clip = captureClipboard(tester);

    final gesture = await beginDrag(tester);
    await endDrag(tester, gesture);

    expect(clip, hasLength(1), reason: '扩选每一格都 notify，不能逐次写剪贴板');
    expect(clip.single, contains('copied-text'));
  });

  testWidgets('只选中空白行不写剪贴板，不清空用户已有内容', (tester) async {
    final term = xterm.Terminal();
    term.onOutput = (_) {};
    // 第 1 行有内容，下面全是空行：空行区拖选得到的是「有选区但没文字」
    term.write(['visible', ...List.filled(20, '')]
        .join(String.fromCharCodes([13, 10])));
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.darkTheme,
      home: Scaffold(
        body: SizedBox(
          width: 800,
          height: 600,
          child: TerminalView(terminal: term, copyOnSelect: true),
        ),
      ),
    ));
    await tester.pumpAndSettle();
    final clip = captureClipboard(tester);

    final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
    const from = Offset(100, 120);
    await gesture.addPointer(location: from);
    await gesture.down(from);
    await tester.pump();
    for (var y = from.dy + 10; y <= 260; y += 10) {
      await gesture.moveTo(Offset(from.dx, y));
      await tester.pump();
    }
    await gesture.up();
    await tester.pump();
    await gesture.removePointer();
    await tester.pump(const Duration(milliseconds: 300));

    expect(term.buffer
        .getText(xterm.BufferRangeLine(
          const xterm.CellOffset(0, 5),
          const xterm.CellOffset(10, 14),
        ))
        .trim(), isEmpty, reason: '前置条件：拖过的这几行确实只有空白');
    expect(clip, isEmpty);
  });

  testWidgets('关掉开关：在途的判定作废，之后的选区也不写', (tester) async {
    await pumpScreen(tester, copyOnSelect: true);
    final clip = captureClipboard(tester);

    final gesture = await beginDrag(tester);
    await gesture.up();
    await tester.pump();
    await gesture.removePointer();
    // 合并窗口还没到，先把开关关掉
    await pumpScreen(tester);
    await tester.pump(const Duration(milliseconds: 500));
    expect(clip, isEmpty, reason: '关掉开关后，在途的那次判定必须作废');

    final gesture2 = await beginDrag(tester);
    await endDrag(tester, gesture2);
    expect(clip, isEmpty);
  });

  testWidgets('视图销毁后监听摘掉，不再写剪贴板', (tester) async {
    await pumpScreen(tester, copyOnSelect: true);
    final clip = captureClipboard(tester);

    final gesture = await beginDrag(tester);
    await gesture.up();
    await tester.pump();
    await gesture.removePointer();

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 1));

    expect(clip, isEmpty);
  });

  testWidgets('Alt+左键换块选/普通左键换回行选：坐标未变不算新复制',
      (tester) async {
    await pumpScreen(tester, copyOnSelect: true);
    final clip = captureClipboard(tester);

    final first = await beginDrag(tester);
    await endDrag(tester, first);
    expect(clip, hasLength(1), reason: '前置条件：先有一次正常复制');
    final copied = clip.single;

    // Alt 按下后 Listener 会把选区模式翻成 block，而旧选区还在：此时 notify 的
    // 坐标与上一次一模一样，只有模式不同。修复前判据把模式算进去，这一下会把
    // 用户从没选过的「同坐标块形态文本」静默写进剪贴板。
    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    expect(HardwareKeyboard.instance.isAltPressed, isTrue,
        reason: '前置条件：Alt 必须真的处于按下态，否则本用例什么都没测到');
    final altDrag = await beginDrag(tester);
    await endDrag(tester, altDrag);
    expect(clip, hasLength(1), reason: '同坐标换块选不应产生第二次写入');
    expect(clip.single, copied, reason: '剪贴板内容必须还是行选那段');

    // 镜像路径：松开 Alt 后普通左键把 block 复位成 line，同理会不该重写。
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    final plainDrag = await beginDrag(tester);
    await endDrag(tester, plainDrag);
    expect(clip, hasLength(1));

    // 反向保护：换了位置的选区照样要真复制，别把去重做成「只复制一次」。
    // 取 dragStart 上方的几行：那里同样是写进去过的正文，不会因选到空行而跳过。
    final elsewhere = await tester.createGesture(kind: PointerDeviceKind.mouse);
    const from = Offset(100, 20);
    await elsewhere.addPointer(location: from);
    await elsewhere.down(from);
    await tester.pump();
    for (var y = from.dy + 10; y <= 90; y += 10) {
      await elsewhere.moveTo(Offset(from.dx, y));
      await tester.pump();
    }
    await elsewhere.up();
    await tester.pump();
    await elsewhere.removePointer();
    await tester.pump(const Duration(milliseconds: 300));
    expect(clip, hasLength(2), reason: '不同坐标的选区必须照常复制');
  });

  testWidgets('双击选中一个词并写剪贴板，不是整行', (tester) async {
    await pumpScreen(tester, copyOnSelect: true);
    final clip = captureClipboard(tester);

    const cell = Offset(240, 110);
    await tester.tapAt(cell);
    await tester.pump(const Duration(milliseconds: 80));
    await tester.tapAt(cell);
    await tester.pump(const Duration(milliseconds: 300));

    // 落点的 x 决定命中哪个词，所以断言「取到一个词」而不是某个固定词：
    // 行内容是 "line 1 ---- copied-text ----"，空格与 '-' 都是分词符，
    // 双击退化成选整行/选缓冲区时会带出空格或被截断的连串。
    final copied = clip.single.trim();
    expect(clip, hasLength(1));
    expect(copied, isNotEmpty, reason: '双击必须产生选区');
    expect(copied, isNot(contains(' ')), reason: '选中范围必须停在词边界');
    expect(const {'line', '1', 'copied', 'text'}, contains(copied),
        reason: '双击只能落在本行的一个词上，实际拿到「$copied」');
  });
}
