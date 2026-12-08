import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:ai_terminal/core/theme.dart';
import 'package:ai_terminal/widgets/ai_fox_avatar.dart';

/// 狐狸头像眨眼的产帧边界。
///
/// 背景：空会话引导块会长期挂在 AI 面板上，无限眨眼会让静止窗口一直重绘
/// （实测 3.2s 一次、每次约 0.3s，空闲平均 4~5fps）。[AiFoxAvatar.maxBlinks]
/// 用来把装饰性动效收敛成"进场有限次"，静置后必须回到零帧。

Widget _wrap(Widget child) =>
    MaterialApp(theme: AppTheme.darkTheme, home: Scaffold(body: child));

void main() {
  testWidgets('maxBlinks 用完后停表，不再调度帧', (tester) async {
    await tester.pumpWidget(_wrap(
      const AiFoxAvatar(
        size: 24,
        // 缩短周期让用例跑得快：两次眨眼 ≈ 2×(160ms + 200ms)，
        // 3 秒足够覆盖初始随机相位（≤200ms）与全部循环。
        blinkInterval: Duration(milliseconds: 200),
        maxBlinks: 2,
      ),
    ));

    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      if (i >= 15 && tester.binding.transientCallbackCount > 0) {
        fail('第 ${i * 100}ms 仍在眨眼：次数用尽后必须停表');
      }
    }

    expect(tester.binding.transientCallbackCount, 0,
        reason: '限定次数用尽后必须停表，否则装饰动效会一直占着刷新率');
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets('maxBlinks 未设时保持无限循环（默认行为不变）', (tester) async {
    await tester.pumpWidget(_wrap(
      const AiFoxAvatar(
        size: 24,
        blinkInterval: Duration(milliseconds: 200),
      ),
    ));

    // 眨眼是「320ms 动画 + 200ms 静默」，任一时刻都可能落在静默段，
    // 因此断言整个窗口内"至少产过一次帧"，而不是最后一次采样。
    var sawAnimation = false;
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      if (tester.binding.transientCallbackCount > 0) sawAnimation = true;
    }

    expect(sawAnimation, isTrue,
        reason: '不传 maxBlinks 的调用点仍应保持原有的持续眨眼');

    // 无限循环的实现在两次眨眼之间挂着一个 Future.delayed；
    // 卸载后把假时钟推过去，让残留定时器收尾（否则测试帧会报 pending timer）。
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('animate=false 时从不产帧', (tester) async {
    await tester.pumpWidget(_wrap(
      const AiFoxAvatar(size: 16, animate: false),
    ));
    await tester.pumpAndSettle();

    expect(tester.binding.transientCallbackCount, 0);
  });
}
