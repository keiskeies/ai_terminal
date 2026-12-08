import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:ai_terminal/core/l10n_holder.dart';
import 'package:ai_terminal/core/theme.dart';
import 'package:ai_terminal/core/theme_colors.dart';
import 'package:ai_terminal/l10n/app_localizations.dart';
import 'package:ai_terminal/l10n/app_localizations_zh.dart';
import 'package:ai_terminal/models/host_config.dart';
import 'package:ai_terminal/models/plan_step.dart';
import 'package:ai_terminal/widgets/host_card.dart';
import 'package:ai_terminal/widgets/plan_panel.dart';

/// 空转回归测试。
///
/// 背景：计划面板「进行中」图标的呼吸动画原先无条件 repeat。任务暂停/取消后
/// PlanStep 状态不回退，图标会永久产帧 —— Impeller 整窗重绘下，一个 13px 图标
/// 能把空闲应用钉在刷新率上（实测 32fps、4060Ti 3D 引擎 10%+）。
///
/// 这里用 [WidgetTester] 的 transientCallbackCount 直接断言"有没有在调度帧"，
/// 而不是断言动画值：前者才是 GPU 占用的根因。

Widget _wrap(Widget child) {
  L10n.setup(AppLocalizationsZh());
  return MaterialApp(
    theme: AppTheme.darkTheme,
    locale: const Locale('zh'),
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: Scaffold(body: Center(child: child)),
  );
}

/// 只有一个"进行中"步骤的计划：唯一的动画源就是这个步骤的图标。
const List<PlanStep> _inProgressSteps = [
  PlanStep(title: '检查磁盘', status: PlanStepStatus.inProgress),
  PlanStep(title: '清理临时文件', status: PlanStepStatus.pending),
];

Widget _panel({required bool pulse}) => _wrap(Builder(
      builder: (context) => PlanPanel(
        steps: _inProgressSteps,
        tc: ThemeColors.of(context),
        initiallyExpanded: true,
        pulseInProgress: pulse,
      ),
    ));

Finder _pulseScale() => find.descendant(
      of: find.byType(PlanPanel),
      matching: find.byType(ScaleTransition),
    );

void main() {
  group('PlanPanel 进行中图标', () {
    testWidgets('pulseInProgress=false 时不产帧，图标定格在完全显示', (tester) async {
      await tester.pumpWidget(_panel(pulse: false));
      await tester.pumpAndSettle();

      expect(tester.binding.transientCallbackCount, 0,
          reason: '静止态不应有任何 ticker 在跑');
      expect(tester.binding.hasScheduledFrame, isFalse);

      final scale = tester.widget<ScaleTransition>(_pulseScale());
      expect(scale.scale.value, 1.0);
      final fade = tester.widget<FadeTransition>(find.descendant(
        of: find.byType(PlanPanel),
        matching: find.byType(FadeTransition),
      ));
      expect(fade.opacity.value, 1.0);
    });

    testWidgets('pulseInProgress=true 时保持呼吸循环', (tester) async {
      await tester.pumpWidget(_panel(pulse: true));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(tester.binding.transientCallbackCount, greaterThanOrEqualTo(1),
          reason: '运行态必须保留设计稿 .pulse 的呼吸效果');
    });

    testWidgets('运行 → 停止：停表并回到定格值', (tester) async {
      await tester.pumpWidget(_panel(pulse: true));
      await tester.pump(const Duration(milliseconds: 400));
      expect(tester.binding.transientCallbackCount, greaterThanOrEqualTo(1));

      await tester.pumpWidget(_panel(pulse: false));
      await tester.pumpAndSettle();

      expect(tester.binding.transientCallbackCount, 0,
          reason: '任务结束后必须停表，否则撤销动画会继续拖住刷新率');
      expect(tester.widget<ScaleTransition>(_pulseScale()).scale.value, 1.0);
    });

    testWidgets('停止 → 运行：重新起循环（避免单向锁死）', (tester) async {
      await tester.pumpWidget(_panel(pulse: false));
      await tester.pumpAndSettle();
      expect(tester.binding.transientCallbackCount, 0);

      await tester.pumpWidget(_panel(pulse: true));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(tester.binding.transientCallbackCount, greaterThanOrEqualTo(1));
    });
  });

  group('HostCard 状态点', () {
    testWidgets('最近一次连接成功不产生常驻动画', (tester) async {
      final host = HostConfig.create(
        id: 'h1',
        name: 'web-01',
        host: '10.0.0.1',
        username: 'root',
        authType: 'password',
      )..lastStatus = 'success';

      await tester.pumpWidget(_wrap(HostCard(host: host)));
      await tester.pumpAndSettle();

      expect(tester.binding.transientCallbackCount, 0,
          reason: '状态点只表达"最近一次连接结果"，不该循环产帧');
      expect(tester.binding.hasScheduledFrame, isFalse);
    });
  });
}
