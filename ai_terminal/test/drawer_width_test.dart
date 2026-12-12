import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:ai_terminal/core/l10n_holder.dart';
import 'package:ai_terminal/l10n/app_localizations.dart';
import 'package:ai_terminal/l10n/app_localizations_zh.dart';
import 'package:ai_terminal/services/mcp_manager.dart';
import 'package:ai_terminal/widgets/nav_drawer.dart';

/// 抽屉宽度：五个分区必须一样宽。
///
/// 原始报障是「抽屉有时候长有时候短，很影响美观」——旧实现按内容量给宽度，
/// 内容多的分区（Agent）把抽屉撑宽，切到「通知」又缩回去。现在的规则：
/// - 窗口 < 640 视为手机：直接占满屏宽；
/// - 桌面端：min(720, 62% × 窗口宽)。
/// 载体只有一个 AnimatedContainer，宽度只依赖窗口宽度，与分区内容无关。
void main() {
  setUp(() {
    McpManager.instance.loadConfigsForTesting([]);
    if (!L10n.isReady) L10n.setup(AppLocalizationsZh());
  });

  tearDown(() {
    McpManager.instance.loadConfigsForTesting([]);
  });

  Future<void> pumpDrawer(
    WidgetTester tester, {
    required String section,
    required Size size,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(ProviderScope(
      child: MaterialApp(
        theme: ThemeData.dark(),
        locale: const Locale('zh'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: NavDrawer(
            section: section,
            onOpenHost: (_) {},
            onRunSnippet: (_) {},
            onRunRunbook: (_) {},
          ),
        ),
      ),
    ));
    await tester.pump();
  }

  /// 抽屉载体的 AnimatedContainer（全树唯一一个，探针验证过）。
  double drawerWidth(WidgetTester tester) {
    final containers = find.byType(AnimatedContainer);
    expect(containers, findsOneWidget, reason: '抽屉载体应当只有一个 AnimatedContainer');
    return tester.getSize(containers.first).width;
  }

  testWidgets('桌面 1400 宽：五个分区同宽 = min(720, 62%) = 720', (tester) async {
    for (final s in NavDrawer.kDrawerSections) {
      await pumpDrawer(
          tester, section: s, size: const Size(1400, 1200));
      expect(drawerWidth(tester), 720.0,
          reason: '分区「${NavDrawer.shortTitles[s]}」宽度偏离 720');
    }
  });

  testWidgets('桌面 1000 宽：62% 生效 = 620，且五个分区仍同宽', (tester) async {
    double? w;
    for (final s in NavDrawer.kDrawerSections) {
      await pumpDrawer(tester, section: s, size: const Size(1000, 1200));
      final got = drawerWidth(tester);
      expect(got, closeTo(1000 * 0.62, 0.01),
          reason: '分区「${NavDrawer.shortTitles[s]}」未按 62% 取宽');
      w ??= got;
      expect(got, w);
    }
  });

  testWidgets('手机 360 宽：占满屏宽', (tester) async {
    for (final s in NavDrawer.kDrawerSections) {
      await pumpDrawer(tester, section: s, size: const Size(360, 800));
      expect(drawerWidth(tester), 360.0,
          reason: '手机宽度下分区「${NavDrawer.shortTitles[s]}」未占满屏宽');
    }
  });
}
