// 键盘弹收时整页到底重建几次 —— 卡顿的直接量化。
//
// 「卡」很难在 widget test 里用量表证明，但「重建次数」是可以精确数的，而且它就是
// 卡顿的成因：终端页 build 一次要重建所有 tab 的工作区（Offstage 只是不 paint，
// 子树照建）加上 Agent 消息列表，所以每多重建一次就多一份实打实的布局开销；Agent
// 内容越多，单次重建越贵 —— 与用户报的「内容多的时候尤其卡」是同一件事。
//
// 判据用 debugOnRebuildDirtyWidget 直接数 TerminalPage 这个元素重建了几次：
// 键盘动画在框架侧就是一次次只改 viewInsets 的 metrics 变化，所以只要页面 element
// 不订阅 viewInsets（用 aspect 化访问器，或用 Builder 把依赖下沉），它一次都不该重建。
// 反向证明见 media_query_rebuild_scope_test.dart：同一个钩子在 aspect-less 的读法下
// 必然计数 >0，所以这里的 0 不是因为钩子收不到事件。
import 'package:flutter/material.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:ai_terminal/main.dart';
import 'package:ai_terminal/pages/terminal_page.dart';
import 'package:ai_terminal/providers/terminal_provider.dart';

/// 冒烟不启真实 PTY：Process.start 在 fake async 下会留下 pending timer。
class _NoConnectTerminalNotifier extends TerminalNotifier {
  _NoConnectTerminalNotifier(super.ref);

  @override
  Future<TerminalTab?> connectLocalTab(
    TerminalTab tab, {
    bool? hadConnectedBefore,
    int? columns,
    int? rows,
  }) async {
    return null;
  }
}

Future<int> _pageRebuildsDuringKeyboardAnimation(
    WidgetTester tester, int frames, double insetDp) async {
  var pageRebuilds = 0;
  var anyRebuild = 0;
  void note(Element element, bool builtOnce) {
    anyRebuild++;
    if (element.widget is TerminalPage) pageRebuilds++;
  }

  final dpr = tester.view.devicePixelRatio;
  debugOnRebuildDirtyWidget = note;
  try {
    // 模拟 IME 逐帧顶起：每帧只有 viewInsets 变
    for (var i = 1; i <= frames; i++) {
      tester.view.viewInsets =
          FakeViewPadding(bottom: insetDp * dpr * i / frames);
      await tester.pump();
    }
    // 再逐帧收回：收起同样是一段动画，卡顿有一半发生在收起时
    for (var i = frames - 1; i >= 0; i--) {
      tester.view.viewInsets =
          FakeViewPadding(bottom: insetDp * dpr * i / frames);
      await tester.pump();
    }
  } finally {
    debugOnRebuildDirtyWidget = null;
  }
  expect(anyRebuild, greaterThan(0),
      reason: '前置条件没成立：这几帧里没有任何重建，说明 viewInsets 没派发到位，'
          '0 次页面重建不能算证据');
  return pageRebuilds;
}

/// 一次 IME 弹出动画大致这么多帧，够覆盖真实动画长度
const int _framesPerAnimation = 18;

/// 真机（小米 10 Pro）逻辑尺寸与键盘高度：393x850 dp、键盘约 300 dp。
///
/// 必须按真机比例给视口。用默认的 800x600 桌面视口顶 300 dp 键盘，正文只剩 40dp，
/// 顶栏本身就要 42dp —— 会先炸 RenderFlex overflow，测的是「视口不够高」而不是重建次数。
const Size _phoneSize = Size(1080, 2340);
const double _phoneDpr = 2.75;
const double _imeInsetDp = 300.0;

void main() {
  testWidgets('键盘弹收动画不重建终端页（一次动画约 $_framesPerAnimation 帧）',
      (tester) async {
    addTearDown(tester.view.reset);
    tester.view
      ..physicalSize = _phoneSize
      ..devicePixelRatio = _phoneDpr
      ..padding = const FakeViewPadding(bottom: 24.0 * _phoneDpr)
      ..viewPadding = const FakeViewPadding(
          top: 32.0 * _phoneDpr, bottom: 24.0 * _phoneDpr);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        terminalProvider.overrideWith((ref) => _NoConnectTerminalNotifier(ref)),
      ],
      child: const AISTerminalApp(),
    ));
    await tester.pump();
    expect(find.byType(TerminalPage), findsOneWidget);

    final rebuilds = await _pageRebuildsDuringKeyboardAnimation(
        tester, _framesPerAnimation, _imeInsetDp);
    expect(rebuilds, 0,
        reason: '键盘动画每帧只改 viewInsets，终端页一次都不该重建；实测 $rebuilds 次，'
            '说明页面 element 仍订阅了 viewInsets/全部 aspect（见 R 规则与 '
            'media_query_rebuild_scope_test.dart）');
  });
}
