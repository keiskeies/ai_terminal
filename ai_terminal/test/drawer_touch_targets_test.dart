import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:ai_terminal/core/db_init.dart';
import 'package:ai_terminal/core/l10n_holder.dart';
import 'package:ai_terminal/l10n/app_localizations.dart';
import 'package:ai_terminal/l10n/app_localizations_zh.dart';
import 'package:ai_terminal/models/host_config.dart';
import 'package:ai_terminal/services/daos.dart';
import 'package:ai_terminal/services/mcp_manager.dart';
import 'package:ai_terminal/widgets/nav_drawer.dart';

/// 抽屉触控目标（WP5b）：按 viewport 宽 < [kDrawerPhoneBreakpoint] 分档。
///
/// - 手机 360 宽：返回 / 关闭 / 主机行编辑都是 40×40（WP5b 手机最小触控目标）；
/// - 桌面 1280 宽：仍是 30×30（设计稿 .drawer-close），不随手机放大；
/// - 360 宽下抽屉顶栏（返回 + 标题 + 关闭）与主机行都不溢出。
///
/// 注意：_IconBox 是私有类，命中区取 Tooltip 包裹的子树尺寸
/// （Tooltip 直接包住 _Tap → Container，尺寸即容器边长）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  setUp(() {
    McpManager.instance.loadConfigsForTesting([]);
    if (!L10n.isReady) L10n.setup(AppLocalizationsZh());
  });

  tearDown(() {
    McpManager.instance.loadConfigsForTesting([]);
  });

  /// 主机分区读 HostsDao.cached；用内存库按生产 schema 建表再灌一条主机。
  ///
  /// 真实 sqflite ffi IO 必须在 tester.runAsync 里跑：testWidgets 的 fake async
  /// 不会推进真实事件循环，直接 await 会一直挂住。
  Future<Database> useRealSchema(WidgetTester tester) async {
    late Database db;
    await tester.runAsync(() async {
      db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath,
          options: OpenDatabaseOptions(singleInstance: false));
      await DbInit.createSchemaForTesting(db);
      HostsDao.databaseOverride = db;
      await HostsDao.loadCache();
    });
    addTearDown(() async {
      await tester.runAsync(() async {
        HostsDao.databaseOverride = null;
        await db.close();
      });
    });
    return db;
  }

  Future<void> seedHost(WidgetTester tester, HostConfig h) async {
    await tester.runAsync(() => HostsDao.upsert(h));
  }

  Future<void> pumpDrawer(
    WidgetTester tester, {
    String section = NavDrawer.sectionSnippets,
    Size size = const Size(360, 780),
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

  testWidgets('手机 360 宽：关闭按钮命中区 40×40，顶栏不溢出', (tester) async {
    await pumpDrawer(tester, size: const Size(360, 780));

    final close = find.byTooltip('关闭 (Esc)');
    expect(close, findsOneWidget);
    final size = tester.getSize(close);
    expect(size.width, greaterThanOrEqualTo(40),
        reason: '手机下关闭按钮宽不足 40（实际 ${size.width}）');
    expect(size.height, greaterThanOrEqualTo(40),
        reason: '手机下关闭按钮高不足 40（实际 ${size.height}）');
    expect(tester.takeException(), isNull, reason: '360 宽下抽屉顶栏溢出');
  });

  testWidgets('手机 360 宽：下钻后的返回按钮也是 40×40', (tester) async {
    await pumpDrawer(tester, size: const Size(360, 780));

    await tester.tap(find.text('新建快捷命令'));
    await tester.pumpAndSettle();

    final back = find.byTooltip('返回上一层');
    expect(back, findsOneWidget);
    final size = tester.getSize(back);
    expect(size.width, greaterThanOrEqualTo(40));
    expect(size.height, greaterThanOrEqualTo(40));
    expect(tester.takeException(), isNull);
  });

  testWidgets('桌面 1280 宽：关闭按钮保持 30×30', (tester) async {
    await pumpDrawer(tester, size: const Size(1280, 900));

    final close = find.byTooltip('关闭 (Esc)');
    expect(close, findsOneWidget);
    final size = tester.getSize(close);
    expect(size.width, 30.0, reason: '桌面下关闭按钮宽度回归（应为 30）');
    expect(size.height, 30.0, reason: '桌面下关闭按钮高度回归（应为 30）');
    expect(tester.takeException(), isNull);
  });

  testWidgets('手机 360 宽：主机分区切到「主机」后编辑按钮 40×40 且不溢出',
      (tester) async {
    await useRealSchema(tester);
    await seedHost(
        tester,
        HostConfig.create(
          id: 'h-touch',
          name: '生产网关-华东一号',
          host: '10.0.0.1',
          username: 'root',
          authType: 'password',
          group: '默认',
        ));

    await pumpDrawer(tester,
        section: NavDrawer.sectionHosts, size: const Size(360, 780));

    // 分区标签「主机」在顶栏，切过去（同 drawer_layers_test 的路径）。
    await tester.tap(find.text('主机').first);
    await tester.pumpAndSettle();
    expect(find.text('生产网关-华东一号'), findsOneWidget);
    expect(tester.takeException(), isNull, reason: '360 宽下主机分区溢出');

    final edit = find.byTooltip('编辑主机');
    expect(edit, findsOneWidget);
    final size = tester.getSize(edit);
    expect(size.width, greaterThanOrEqualTo(40),
        reason: '手机下主机编辑按钮宽不足 40（实际 ${size.width}）');
    expect(size.height, greaterThanOrEqualTo(40),
        reason: '手机下主机编辑按钮高不足 40（实际 ${size.height}）');
  });

  testWidgets('桌面 1280 宽：主机编辑按钮保持 30×30', (tester) async {
    await useRealSchema(tester);
    await seedHost(
        tester,
        HostConfig.create(
          id: 'h-touch-desktop',
          name: '生产网关',
          host: '10.0.0.1',
          username: 'root',
          authType: 'password',
          group: '默认',
        ));

    await pumpDrawer(tester,
        section: NavDrawer.sectionHosts, size: const Size(1280, 900));

    final edit = find.byTooltip('编辑主机');
    expect(edit, findsOneWidget);
    final size = tester.getSize(edit);
    expect(size.width, 30.0);
    expect(size.height, 30.0);
    expect(tester.takeException(), isNull);
  });
}
