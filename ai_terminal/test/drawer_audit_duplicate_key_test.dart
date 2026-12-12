import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:ai_terminal/core/l10n_holder.dart';
import 'package:ai_terminal/l10n/app_localizations.dart';
import 'package:ai_terminal/l10n/app_localizations_zh.dart';
import 'package:ai_terminal/services/daos.dart';
import 'package:ai_terminal/services/mcp_manager.dart';
import 'package:ai_terminal/widgets/nav_drawer.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// 同内容审计行不能把抽屉搞崩。
///
/// 两张内容完全相同（同 timestamp 同 command）的卡，GlobalKey 一旦按内容裸
/// 生成就会在同一棵元素树里重复 —— Flutter 直接断言崩（「Duplicate GlobalKey
/// detected in widget tree」）。nav_drawer 的 `_auditCardKeys` 给同内容行加
/// 「#出现次序」后缀就是为了这个。审计行恰恰最容易撞：Agent 连点重试、批量
/// 拦截同一条命令，毫秒级同 ts 同 command 是真会发生的。
///
/// 走数据库注入而不是 `AuditLogsDao.add`：add 自己盖 `DateTime.now()`，测试
/// 控制不了 timestamp，撞不出「同内容」。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  // 与 db_init 的 audit_logs 同构（少 metadata 列不影响本用例）。
  const auditTable = '''
    CREATE TABLE audit_logs (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      timestamp INTEGER NOT NULL,
      hostId TEXT NOT NULL,
      command TEXT NOT NULL,
      safetyLevel TEXT NOT NULL,
      output TEXT,
      executed INTEGER NOT NULL
    )
  ''';

  setUp(() {
    McpManager.instance.loadConfigsForTesting([]);
    if (!L10n.isReady) L10n.setup(AppLocalizationsZh());
  });

  tearDown(() async {
    AuditLogsDao.databaseOverride = null;
    AuditLogsDao.resetCacheForTesting();
  });

  testWidgets('两条同 ts 同命令的审计卡共存不崩，展开收起也不崩', (tester) async {
    // testWidgets 跑在 FakeAsync 里，databaseFactoryFfi 的后台 isolate 消息
    // 永远送不回来，await 直接挂死（audit_metadata_security_test 用普通 test()
    // 才没事）。widget 测试必须走 NoIsolate 工厂，同线程同步执行。
    final db = await databaseFactoryFfiNoIsolate.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(singleInstance: false));
    await db.execute(auditTable);
    // 同 timestamp、同 command、同 host —— 抽屉里两行标题一模一样。
    for (var i = 0; i < 2; i++) {
      await db.insert('audit_logs', {
        'timestamp': 1765600000000,
        'hostId': 'h1',
        'command': 'systemctl restart nginx',
        'safetyLevel': 'warn',
        'output': 'ok $i',
        'executed': 1,
      });
    }
    AuditLogsDao.databaseOverride = db;
    await AuditLogsDao.loadCache();
    addTearDown(() async {
      AuditLogsDao.databaseOverride = null;
      await db.close();
    });
    // 缓存里必须真有这两条同内容行，否则下面全是空测。
    final rows = AuditLogsDao.getCachedRecentLogs(limit: 10);
    expect(rows, hasLength(2));
    expect(rows[0]['timestamp'], rows[1]['timestamp']);
    expect(rows[0]['command'], rows[1]['command']);

    tester.view.physicalSize = const Size(900, 900);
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
            section: NavDrawer.sectionAudit,
            onOpenHost: (_) {},
            onRunSnippet: (_) {},
            onRunRunbook: (_) {},
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();

    // 挂载本身：key 重复在 build 期就抛，能走到这里说明后缀生效。
    expect(tester.takeException(), isNull);
    expect(find.textContaining('systemctl restart nginx'), findsNWidgets(2));

    // 展开/收起一轮：带 key 的子树重挂载是第二个触发点。
    await tester.tap(find.textContaining('systemctl restart nginx').first);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.tap(find.textContaining('systemctl restart nginx').first);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
