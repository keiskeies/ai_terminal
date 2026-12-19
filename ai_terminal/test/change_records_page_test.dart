// 变更台账页 widget 测试（WP1 / WP2 / WP3 / WP4 / WP5 的页面拼装口径）。
//
// 只验证页面这一层"拼装得对不对"：状态徽标 6 态、详情四段按判定口径显隐、
// 旧记录不给出推断性回滚结论、搜索 / 筛选 / 加载更多。底层判定与落库由
// risk_explainer_test / change_record_service_test / change_records_dao_test 覆盖。
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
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
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Database db;

  Future<void> seed(ChangeRecord r) => ChangeRecordsDao.upsert(r);

  setUpAll(() async {
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    await DbInit.createSchemaForTesting(db);
    ChangeRecordsDao.databaseOverride = db;

    final now = DateTime(2026, 12, 19, 10, 3);
    await seed(ChangeRecord(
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
    await seed(ChangeRecord(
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
    await seed(ChangeRecord(
      id: 'r3',
      hostId: 'web-01',
      command: 'file_patch\n  path: /var/www/app/config.yaml',
      type: ChangeType.fileOperation,
      source: 'file_patch',
      targets: const ['/var/www/app/config.yaml'],
      diffAdditions: 12,
      diffDeletions: 3,
      exitCode: 0,
      durationMs: 542,
      timestamp: now.subtract(const Duration(minutes: 4)),
      success: true,
      rollbackStatus: ChangeRollbackStatus.skippedUserModified,
      rollbackAt: now,
    ));
    await seed(ChangeRecord(
      id: 'r4',
      hostId: 'web-01',
      command: 'rm -rf /var/www/html/cache',
      type: ChangeType.fileOperation,
      source: 'shell',
      timestamp: now.subtract(const Duration(minutes: 6)),
      success: false,
      rollbackStatus: ChangeRollbackStatus.skippedIrreversible,
      rollbackAt: now,
    ));
    await seed(ChangeRecord(
      id: 'r5',
      hostId: 'web-01',
      command: 'sudo chmod 600 /etc/ssh/sshd_config',
      type: ChangeType.permission,
      source: 'shell',
      timestamp: now.subtract(const Duration(minutes: 8)),
      success: true,
      rollbackStatus: ChangeRollbackStatus.notProcessed,
      rollbackAt: now,
    ));
    await seed(ChangeRecord(
      id: 'r7',
      hostId: 'web-01',
      command: 'runbook_run deploy',
      type: ChangeType.other,
      source: 'runbook_run',
      targets: const ['web-01'],
      timestamp: now.subtract(const Duration(minutes: 10)),
      success: true,
    ));
    await seed(ChangeRecord(
      id: 'r6',
      hostId: 'web-01',
      command: 'local_file_delete\n  path: /home/deploy/notes.md',
      type: ChangeType.fileOperation,
      source: null,
      timestamp: now.subtract(const Duration(days: 2)),
      success: true,
    ));
    // 第二台主机：验证全主机总览的按主机聚合（不影响 web-01 明细用例）
    await seed(ChangeRecord(
      id: 'db-1',
      hostId: 'db-01',
      command: 'sudo systemctl restart postgresql',
      type: ChangeType.restartService,
      rollbackCommand: 'sudo systemctl stop postgresql',
      timestamp: now.subtract(const Duration(minutes: 20)),
      success: true,
    ));
    // 100 条更早的填充记录：让 web-01 总数 107 触发「加载更多」（_pageSize = 100）
    for (var i = 0; i < 100; i++) {
      await seed(ChangeRecord(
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

  /// 等待异步查询（真实 sqlite Future）落库结果并渲染：
  /// widget 测试运行在 FakeAsync 里，DB 的 Future 需要 runAsync 推动真实
  /// 事件循环；同时页面加载中有无限旋转的 CircularProgressIndicator，
  /// 不能用 pumpAndSettle（永远不会收敛）。
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 4; i++) {
      await tester
          .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
      await tester.pump(const Duration(milliseconds: 16));
    }
  }

  Future<void> pumpPage(WidgetTester tester, {String? hostId = 'web-01'}) async {
    // 放大视口：一屏放下种子的前几张卡片（ListView.builder 视口外不建树）
    tester.view.physicalSize = const Size(1280, 3000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    L10n.setup(AppLocalizationsZh());
    final hosts = [
      HostConfig.create(
        id: 'web-01',
        name: 'web-01 生产网关',
        host: '10.0.0.11',
        username: 'deploy',
        authType: 'password',
      ),
      HostConfig.create(
        id: 'db-01',
        name: 'db-01 数据库主库',
        host: '10.0.0.21',
        username: 'dba',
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
        home: ChangeRecordsPage(hostId: hostId),
      ),
    ));
    await tester.pump();
    await settle(tester);
  }

  Finder cardOf(String command) => find.ancestor(
        of: find.text(command),
        matching: find.byType(Card),
      );

  Future<void> expandCard(WidgetTester tester, String command) async {
    final card = cardOf(command);
    final toggle = find.descendant(of: card, matching: find.text('展开详情'));
    await tester.tap(toggle);
    await tester.pump();
  }

  testWidgets('6 态回滚徽标 + failed 底部失败原因 + 加载更多计数', (tester) async {
    await pumpPage(tester);

    expect(find.text('回滚失败'), findsOneWidget);
    expect(find.text('已撤销'), findsOneWidget);
    expect(find.text('已跳过·被手工修改'), findsOneWidget);
    expect(find.text('已跳过·不可逆'), findsOneWidget);
    expect(find.text('未处理'), findsOneWidget);
    expect(find.textContaining('上次回滚失败：sudo: a terminal is required'),
        findsOneWidget);

    // 107 条：首屏 100 条 + 加载更多
    await tester.scrollUntilVisible(find.text('加载更多'), 600,
        scrollable: find.byType(Scrollable).first);
    expect(find.text('已显示 100 / 共 107'), findsOneWidget);
    await tester.tap(find.text('加载更多'));
    await tester.pump();
    await settle(tester);
    expect(find.text('加载更多'), findsNothing);
    expect(find.text('已显示 100 / 共 107'), findsNothing);
  });

  testWidgets('全主机总览按服务器聚合：主机卡片统计 + 进入明细 + 返回', (tester) async {
    await pumpPage(tester, hostId: null);

    // 汇总行与两张主机卡片（web-01 107 条 / db-01 1 条，最近变更倒序）
    expect(find.text('2 台主机'), findsOneWidget);
    expect(find.text('共 108 条记录'), findsOneWidget);
    expect(find.text('web-01 生产网关'), findsOneWidget);
    expect(find.text('db-01 数据库主库'), findsOneWidget);
    expect(find.text('deploy@10.0.0.11'), findsOneWidget);
    expect(find.text('dba@10.0.0.21'), findsOneWidget);
    expect(find.text('回滚失败 1'), findsOneWidget);
    expect(find.text('可撤销 1'), findsNWidgets(2));
    expect(find.text('107'), findsOneWidget);
    // 总览视图下不直接渲染时间线卡片
    expect(find.text('sudo systemctl restart nginx'), findsNothing);

    // 点击主机卡片进入该主机明细（保留聚合视图的其他筛选）
    await tester.tap(find.text('web-01 生产网关'));
    await tester.pump();
    await settle(tester);
    expect(find.text('全部主机'), findsOneWidget);
    expect(find.text('共 107 条'), findsOneWidget);
    expect(find.text('sudo systemctl restart nginx'), findsOneWidget);

    // 返回全部主机
    await tester.tap(find.text('全部主机'));
    await tester.pump();
    await settle(tester);
    expect(find.text('2 台主机'), findsOneWidget);
    expect(find.text('sudo systemctl restart nginx'), findsNothing);
  });

  testWidgets('展开详情：四段内容按记录各自折叠，互不串行', (tester) async {
    await pumpPage(tester);

    await expandCard(tester, 'sudo systemctl restart nginx');
    final card1 = cardOf('sudo systemctl restart nginx');
    expect(
        find.descendant(of: card1, matching: find.text('这条命令做什么')),
        findsOneWidget);
    expect(
        find.descendant(of: card1, matching: find.textContaining('部分还原')),
        findsOneWidget);
    expect(
        find.descendant(of: card1, matching: find.textContaining('可直接撤销')),
        findsOneWidget);
    expect(
        find.descendant(of: card1, matching: find.text('执行证据')),
        findsOneWidget);

    // 第二条默认仍折叠，展开后各自持有详情
    await expandCard(tester, 'sudo apt-get install -y nginx');
    expect(find.text('这条命令做什么'), findsNWidgets(2));
    // 重新折叠第一条：只剩第二条展开
    final toggle1 =
        find.descendant(of: card1, matching: find.text('收起详情'));
    await tester.tap(toggle1);
    await tester.pump();
    expect(find.text('这条命令做什么'), findsOneWidget);
    expect(
        find.descendant(
            of: cardOf('sudo apt-get install -y nginx'),
            matching: find.text('这条命令做什么')),
        findsOneWidget);
  });

  testWidgets('工具记录与旧记录的回滚方式口径', (tester) async {
    await pumpPage(tester);

    // 工具记录（file_patch）：影响来自工具文案 + 还原提示作为回滚方式 + diff 证据
    await expandCard(tester, 'file_patch\n  path: /var/www/app/config.yaml');
    final toolCard = cardOf('file_patch\n  path: /var/www/app/config.yaml');
    expect(
        find.descendant(
            of: toolCard, matching: find.textContaining('自动备份')),
        findsOneWidget);
    expect(
        find.descendant(
            of: toolCard,
            matching: find.textContaining('生成的备份可在改动记录放回原路径')),
        findsOneWidget);
    expect(
        find.descendant(
            of: toolCard, matching: find.textContaining('+12')),
        findsOneWidget);
    expect(
        find.descendant(
            of: toolCard, matching: find.textContaining('-3')),
        findsOneWidget);

    // 判不出可逆性的工具（runbook_run：能力矩阵声明 unknown）：写"无法确认是否能
    // 还原"并附工具还原提示，不写"不可自动撤销"
    await expandCard(tester, 'runbook_run deploy');
    final unknownCard = cardOf('runbook_run deploy');
    expect(
        find.descendant(
            of: unknownCard, matching: find.textContaining('无法确认是否能还原')),
        findsOneWidget);
    expect(
        find.descendant(
            of: unknownCard, matching: find.textContaining('工作流没有内置自动回滚')),
        findsOneWidget);
    expect(
        find.descendant(
            of: unknownCard, matching: find.textContaining('不可自动撤销')),
        findsNothing);

    // 旧记录（source=null 的文件类）：只给影响与已落库事实，不给推断性结论/证据段
    const legacyCmd = 'local_file_delete\n  path: /home/deploy/notes.md';
    await expandCard(tester, legacyCmd);
    final legacyCard = cardOf(legacyCmd);
    expect(
        find.descendant(
            of: legacyCard, matching: find.text('这条命令做什么')),
        findsOneWidget);
    expect(
        find.descendant(
            of: legacyCard, matching: find.textContaining('无自动回滚方式')),
        findsNothing);
    expect(
        find.descendant(of: legacyCard, matching: find.text('执行证据')),
        findsNothing);
  });

  testWidgets('搜索与"仅回滚失败"筛选：条件变化重置列表，可清除', (tester) async {
    await pumpPage(tester);

    // 搜索 nginx：命中 command 文本；不含 nginx 的 file_patch 卡片被过滤
    // 搜索输入有 250ms 防抖：pump 推进定时器后再等查询落库
    await tester.tap(find.byIcon(Icons.search));
    await tester.pump();
    await tester.enterText(find.byType(TextField), 'nginx');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    await settle(tester);
    expect(find.text('sudo systemctl restart nginx'), findsOneWidget);
    expect(find.text('sudo apt-get install -y nginx'), findsOneWidget);
    expect(find.text('file_patch\n  path: /var/www/app/config.yaml'),
        findsNothing);
    // 搜索状态行展示关键字 Chip（条件生效时可见）
    expect(find.textContaining('搜索：nginx'), findsOneWidget);

    await tester.tap(find.byTooltip('退出搜索'));
    await tester.pump();
    await settle(tester);
    expect(find.text('file_patch\n  path: /var/www/app/config.yaml'),
        findsOneWidget);

    // 筛选菜单：仅回滚失败 → 只剩 failed 记录
    // 弹窗打开/关闭有 300ms 动画，等动画收敛再点（否则命中位置还在过渡）
    await tester.tap(find.byIcon(Icons.filter_list));
    await tester.pumpAndSettle(const Duration(milliseconds: 50));
    await tester.tap(find.text('仅回滚失败'));
    await tester.pumpAndSettle(const Duration(milliseconds: 50));
    await settle(tester);
    expect(find.text('sudo systemctl restart nginx'), findsOneWidget);
    expect(find.text('sudo apt-get install -y nginx'), findsNothing);
    expect(find.text('file_patch\n  path: /var/www/app/config.yaml'),
        findsNothing);

    // 清除筛选恢复全部
    await tester.tap(find.text('清除筛选'));
    await tester.pump();
    await settle(tester);
    expect(find.text('sudo apt-get install -y nginx'), findsOneWidget);
    expect(find.text('file_patch\n  path: /var/www/app/config.yaml'),
        findsOneWidget);
  });

  testWidgets('hostId 变化（同路由复用 State）重置默认筛选并重新查询', (tester) async {
    tester.view.physicalSize = const Size(1280, 3000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    L10n.setup(AppLocalizationsZh());
    final hosts = [
      HostConfig.create(
        id: 'web-01',
        name: 'web-01 生产网关',
        host: '10.0.0.11',
        username: 'deploy',
        authType: 'password',
      ),
      HostConfig.create(
        id: 'db-01',
        name: 'db-01 数据库主库',
        host: '10.0.0.21',
        username: 'dba',
        authType: 'password',
      ),
    ];
    final hostIdNotifier = ValueNotifier<String?>('web-01');
    addTearDown(hostIdNotifier.dispose);

    await tester.pumpWidget(ProviderScope(
      overrides: [
        hostsProvider.overrideWith((ref) => _FakeHostsNotifier(hosts)),
      ],
      child: MaterialApp(
        theme: AppTheme.darkTheme,
        locale: const Locale('zh'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: ValueListenableBuilder<String?>(
          valueListenable: hostIdNotifier,
          builder: (_, hostId, __) => ChangeRecordsPage(hostId: hostId),
        ),
      ),
    ));
    await tester.pump();
    await settle(tester);
    expect(find.text('共 107 条'), findsOneWidget);

    // 先在 web-01 上带关键词筛选，再切到 db-01：关键词与旧结果都必须清掉
    await tester.tap(find.byIcon(Icons.search));
    await tester.pump();
    await tester.enterText(find.byType(TextField), 'nginx');
    await tester.pump(const Duration(milliseconds: 250));
    await settle(tester);
    expect(find.textContaining('搜索：nginx'), findsOneWidget);

    hostIdNotifier.value = 'db-01';
    await tester.pump();
    // 切主机后的第一帧（新查询尚未返回）不能残留上一台主机的记录
    expect(find.text('sudo systemctl restart nginx'), findsNothing,
        reason: 'didUpdateWidget 必须立刻清空旧视图数据，不能等新结果');
    await settle(tester);

    expect(find.text('共 1 条'), findsOneWidget);
    expect(find.text('sudo systemctl restart postgresql'), findsOneWidget);
    expect(find.text('sudo systemctl restart nginx'), findsNothing,
        reason: '上一台主机的记录不能残留');
    expect(find.textContaining('搜索：nginx'), findsNothing,
        reason: '切主机重置为该主机默认筛选，不沿用上一台主机的关键词');
  });
}
