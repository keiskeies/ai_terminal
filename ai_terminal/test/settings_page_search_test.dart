import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:ai_terminal/core/l10n_holder.dart';
import 'package:ai_terminal/core/settings_catalog.dart';
import 'package:ai_terminal/core/theme.dart';
import 'package:ai_terminal/l10n/app_localizations.dart';
import 'package:ai_terminal/l10n/app_localizations_zh.dart';
import 'package:ai_terminal/pages/settings_page.dart';
import 'package:ai_terminal/services/daos.dart';
import 'package:ai_terminal/services/mcp_manager.dart';

/// 整页设置（`/settings/<id>`）也有搜索，而且和抽屉走同一套过滤逻辑。
///
/// 钉死这几条：
/// 1. 输入「超时」只剩 Agent 组，且选项直接可见（整页的组本来就常驻展开）；
/// 2. 搜组名 / 英文关键词都能命中；
/// 3. 无命中给空态，不显示八组；
/// 4. 清空后八组 + 「管理」+「关于」恢复；
/// 5. 360 宽下搜索与过滤结果不溢出。
///
/// 默认（无 query）的「八组常驻可见、无折叠箭头」契约由
/// `settings_page_layout_test.dart` 守着。
void main() {
  setUp(() {
    McpManager.instance.loadConfigsForTesting([]);
    if (!L10n.isReady) L10n.setup(AppLocalizationsZh());
    SettingsDao.cachedMap;
  });

  tearDown(() {
    McpManager.instance.loadConfigsForTesting([]);
  });

  Future<void> pumpSettings(
    WidgetTester tester, {
    Size size = const Size(1200, 6000),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(ProviderScope(
      child: MaterialApp(
        theme: AppTheme.darkTheme,
        locale: const Locale('zh'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const SettingsPage(),
      ),
    ));
    await tester.pump();
  }

  Future<void> search(WidgetTester tester, String q) async {
    await tester.enterText(find.byType(TextField).first, q);
    await tester.pumpAndSettle();
  }

  testWidgets('设置页有搜索框，输入「超时」只剩 Agent 组且选项可见', (tester) async {
    await pumpSettings(tester);

    // 列表里其它组自带输入框（如 Webhook 地址），搜索框是第一个。
    expect(find.byType(TextField), findsWidgets);
    expect(find.text('搜索设置项'), findsOneWidget);

    await search(tester, '超时');

    expect(find.text('Agent'), findsOneWidget, reason: '「超时」属于 Agent 组');
    expect(find.text('单步响应超时'), findsOneWidget, reason: '整页组常驻展开，命中即见选项');
    expect(find.text('终端'), findsNothing, reason: '没命中的组要隐藏');
    expect(find.text('通知'), findsNothing);
  });

  testWidgets('搜组名与英文关键词都能命中', (tester) async {
    await pumpSettings(tester);

    await search(tester, 'mcp');
    expect(find.text('MCP 服务器'), findsOneWidget);
    expect(find.text('终端'), findsNothing);

    await search(tester, '终端');
    // 搜索框输入文字与组标题同名，两处都会命中，用 findsWidgets。
    expect(find.text('终端'), findsWidgets);
    expect(find.text('MCP 服务器'), findsNothing);

    await search(tester, 'endpoint');
    expect(find.text('AI 模型'), findsOneWidget);
    expect(find.text('终端'), findsNothing);
  });

  testWidgets('搜索无命中给空态，不显示八组、管理区与关于区', (tester) async {
    await pumpSettings(tester);
    await search(tester, 'zzz不存在');

    expect(find.textContaining('没有叫'), findsOneWidget);
    for (final e in kSettingsEntries) {
      expect(find.text(e.title), findsNothing, reason: '无命中时不应显示「${e.title}」');
    }
    expect(find.text('管理'), findsNothing);
    expect(find.text('关于'), findsNothing);
  });

  testWidgets('搜索时隐藏管理区与关于区，清空后八组与关于区恢复', (tester) async {
    await pumpSettings(tester);
    await search(tester, '超时');
    expect(find.text('终端'), findsNothing);
    expect(find.text('管理'), findsNothing);
    expect(find.text('关于'), findsNothing);

    await search(tester, '');
    for (final e in kSettingsEntries) {
      expect(find.text(e.title), findsOneWidget, reason: '恢复后缺「${e.title}」');
    }
    expect(find.text('管理'), findsOneWidget);
    await tester.scrollUntilVisible(find.text('关于'), 240,
        scrollable: find.byType(Scrollable).first);
    expect(find.text('关于'), findsOneWidget);
  });

  testWidgets('搜索框有内容时出现 ✕，点击清空并恢复八组', (tester) async {
    await pumpSettings(tester);

    Finder clearBtn() => find.descendant(
          of: find.byType(TextField).first,
          matching: find.byIcon(Icons.close_rounded),
        );

    expect(clearBtn(), findsNothing, reason: '空查询不该有清空按钮');

    await search(tester, '超时');
    expect(clearBtn(), findsOneWidget);

    await tester.tap(clearBtn());
    await tester.pumpAndSettle();

    expect(clearBtn(), findsNothing, reason: '清空后按钮应当消失');
    for (final e in kSettingsEntries) {
      expect(find.text(e.title), findsOneWidget, reason: '恢复后缺「${e.title}」');
    }
  });

  testWidgets('手机宽度 360 下设置页搜索与过滤结果不溢出', (tester) async {
    await pumpSettings(tester, size: const Size(360, 780));
    expect(tester.takeException(), isNull);

    await search(tester, '超时');
    expect(tester.takeException(), isNull);

    await search(tester, 'zzz不存在');
    expect(tester.takeException(), isNull);

    await search(tester, '');
    expect(tester.takeException(), isNull);
  });
}
