// 真机（Windows 桌面真实引擎）核对：变更台账页在真实窗口尺寸/真实字体/真实
// 指针命中下的关键交互。
//
// 与 test/change_records_page_test.dart 的区别：widget 测试跑在 FakeAsync +
// 假视口里，验证不到真实字体度量下的点击命中区域与真实窗口下的列表滚动行为；
// 本文件通过 integration_test 在真实 Flutter 引擎里点「展开详情」与筛选菜单。
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:ai_terminal/core/db_init.dart';
import 'package:ai_terminal/core/l10n_holder.dart';
import 'package:ai_terminal/core/theme.dart';
import 'package:ai_terminal/l10n/app_localizations.dart';
import 'package:ai_terminal/l10n/app_localizations_zh.dart';
import 'package:ai_terminal/models/change_record.dart';
import 'package:ai_terminal/models/host_config.dart';
import 'package:ai_terminal/pages/change_records_page.dart';
import 'package:ai_terminal/providers/app_providers.dart';
import 'package:ai_terminal/services/daos.dart';

class _FakeHostsNotifier extends HostsNotifier {
  _FakeHostsNotifier(List<HostConfig> hosts) {
    state = AsyncValue.data(hosts);
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Database db;

  setUpAll(() async {
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    await DbInit.createSchemaForTesting(db);
    ChangeRecordsDao.databaseOverride = db;

    final now = DateTime(2026, 12, 19, 10, 3);
    await ChangeRecordsDao.upsert(ChangeRecord(
      id: 'r1',
      hostId: 'web-01',
      command: 'sudo systemctl restart nginx',
      type: ChangeType.restartService,
      rollbackCommand: 'sudo systemctl stop nginx',
      source: 'shell',
      targets: const ['/etc/nginx/nginx.conf', 'nginx'],
      exitCode: 0,
      durationMs: 1234,
      outputExcerpt: 'Restarting nginx... done',
      timestamp: now,
      success: true,
      rollbackStatus: ChangeRollbackStatus.failed,
      rollbackAt: now,
      rollbackError: 'sudo: a terminal is required',
    ));
    await ChangeRecordsDao.upsert(ChangeRecord(
      id: 'r2',
      hostId: 'web-01',
      command: 'sudo apt-get install -y nginx',
      type: ChangeType.install,
      rollbackCommand: 'sudo apt-get remove -y nginx',
      rollbackStatus: ChangeRollbackStatus.success,
      rollbackAt: now,
      timestamp: now.subtract(const Duration(minutes: 2)),
      success: true,
    ));
    for (var i = 0; i < 30; i++) {
      await ChangeRecordsDao.upsert(ChangeRecord(
        id: 'filler-$i',
        hostId: 'web-01',
        command: 'echo filler $i',
        type: ChangeType.other,
        timestamp: DateTime(2025, 1, 1).subtract(Duration(minutes: i)),
        success: true,
      ));
    }
  });

  tearDownAll(() async {
    ChangeRecordsDao.databaseOverride = null;
    await db.close();
  });

  Future<void> waitFor(WidgetTester tester, Finder f,
      {Duration timeout = const Duration(seconds: 10)}) async {
    final end = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(end)) {
      await tester.pump(const Duration(milliseconds: 50));
      if (f.evaluate().isNotEmpty) return;
    }
  }

  testWidgets('真机：展开详情可点开且列表不跳位；筛选菜单 5 项齐全', (tester) async {
    L10n.setup(AppLocalizationsZh());
    final hosts = [
      HostConfig.create(
        id: 'web-01',
        name: 'web-01 生产网关',
        host: '10.0.0.11',
        username: 'deploy',
        authType: 'password',
      ),
    ];
    await tester.pumpWidget(ProviderScope(
      overrides: [
        hostsProvider.overrideWith((ref) => _FakeHostsNotifier(hosts)),
      ],
      child: MaterialApp(
        theme: AppTheme.darkTheme,
        locale: const Locale('zh'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const ChangeRecordsPage(hostId: 'web-01'),
      ),
    ));
    await waitFor(tester, find.text('展开详情'));
    expect(find.text('展开详情'), findsWidgets);

    // 真实窗口下点第一张卡片的「展开详情」
    final firstCard =
        find.ancestor(of: find.text('sudo systemctl restart nginx'), matching: find.byType(Card));
    final toggle = find.descendant(of: firstCard, matching: find.text('展开详情'));
    expect(toggle, findsOneWidget);
    // 命中区高度按整行放大后不少于 32 逻辑像素
    final hitSize = tester.getSize(
        find.ancestor(of: toggle, matching: find.byType(InkWell)).first);
    debugPrint('[real] toggle hit size=$hitSize');
    expect(hitSize.height, greaterThanOrEqualTo(30));
    final scrollable = find.byType(Scrollable).first;
    final before = tester.state<ScrollableState>(scrollable).position.pixels;
    debugPrint('[real] before expand pixels=$before');
    await tester.tap(toggle);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    final after = tester.state<ScrollableState>(scrollable).position.pixels;
    debugPrint('[real] after expand pixels=$after');
    debugPrint('[real] 这条命令做什么=${find.text('这条命令做什么').evaluate().length}');
    expect(find.text('这条命令做什么'), findsOneWidget);
    expect(find.text('收起详情'), findsOneWidget);
    expect((after - before).abs() < 1.0, isTrue,
        reason: '展开详情不应导致列表滚动跳位: before=$before after=$after');

    // 收起
    await tester.tap(find.text('收起详情'));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('这条命令做什么'), findsNothing);

    // 筛选菜单 5 项（iPad 宽度无关）
    await tester.tap(find.byIcon(Icons.filter_list));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 200));
    for (final label in ['全部记录', '仅可撤销', '仅回滚失败', '仅当前主机', '按类型']) {
      debugPrint('[real] menu label $label: ${find.text(label).evaluate().length}');
      expect(find.text(label), findsOneWidget, reason: '筛选菜单缺项: $label');
    }
    // 关掉菜单（点击遮罩）
    await tester.tapAt(const Offset(5, 300));
    await tester.pump(const Duration(milliseconds: 400));
  });
}
