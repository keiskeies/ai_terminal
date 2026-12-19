// schema v17 → v18 迁移（change_records 追加 10 列 + 旧 rolledBack 回填）。
//
// 不依赖加密与平台路径：直接用 sqfliteFfi 打开内存库，手工建 v17 形态的表。
// 防的回归：
// - 迁移漏加列 → 新代码 upsert 直接报 "no column named ..."；
// - 旧 rolledBack=1 的行没有映射成 rollbackStatus='success' → 新旧口径打架；
// - 回填条件写宽了（不带 IS NULL）→ 重复迁移时覆盖掉已经写下的真实回滚结果；
// - 合成/极老库没有 change_records 表时迁移崩溃。
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:ai_terminal/core/db_init.dart';

/// v17 时的 change_records（升级前形态，没有任何 v18 新列）
const _v17ChangeRecordsDdl = '''
  CREATE TABLE change_records (
    id TEXT PRIMARY KEY,
    hostId TEXT NOT NULL,
    command TEXT NOT NULL,
    type TEXT NOT NULL,
    rollbackCommand TEXT,
    rollbackDescription TEXT,
    localRestoreFrom TEXT,
    localRestoreTo TEXT,
    timestamp INTEGER NOT NULL,
    success INTEGER NOT NULL,
    username TEXT,
    conversationId TEXT,
    rolledBack INTEGER NOT NULL DEFAULT 0,
    taskId TEXT,
    checkpointId TEXT,
    planId TEXT
  )
''';

/// v18 时的 change_records（已有 v18 的 10 个新列，但还没有 v19 的两个复合索引）
const _v18ChangeRecordsDdl = '''
  CREATE TABLE change_records (
    id TEXT PRIMARY KEY,
    hostId TEXT NOT NULL,
    command TEXT NOT NULL,
    type TEXT NOT NULL,
    rollbackCommand TEXT,
    rollbackDescription TEXT,
    localRestoreFrom TEXT,
    localRestoreTo TEXT,
    timestamp INTEGER NOT NULL,
    success INTEGER NOT NULL,
    username TEXT,
    conversationId TEXT,
    rolledBack INTEGER NOT NULL DEFAULT 0,
    taskId TEXT,
    checkpointId TEXT,
    planId TEXT,
    source TEXT,
    targets TEXT,
    exitCode INTEGER,
    durationMs INTEGER,
    outputExcerpt TEXT,
    diffAdditions INTEGER,
    diffDeletions INTEGER,
    rollbackStatus TEXT,
    rollbackAt INTEGER,
    rollbackError TEXT
  )
''';

/// v19 新增的两个复合索引（与生产 db_init.dart 一致）
const _v19CompositeIndexes = {
  'idx_change_records_host_timestamp': ['hostId', 'timestamp'],
  'idx_change_records_conv_timestamp': ['conversationId', 'timestamp'],
};

/// v18 新增的 10 列（与生产 db_init.dart 一致）
const _v18NewColumns = [
  'source',
  'targets',
  'exitCode',
  'durationMs',
  'outputExcerpt',
  'diffAdditions',
  'diffDeletions',
  'rollbackStatus',
  'rollbackAt',
  'rollbackError',
];

Future<Set<String>> _columns(Database db, String table) async {
  final rows = await db.rawQuery('PRAGMA table_info($table)');
  return rows.map((r) => r['name'] as String).toSet();
}

/// 某张表上的显式索引名（排除 sqlite 自动索引）
Future<Set<String>> _indexes(Database db, String table) async {
  final rows = await db.rawQuery(
    "SELECT name FROM sqlite_master "
    "WHERE type = 'index' AND tbl_name = ? AND name NOT LIKE 'sqlite_%'",
    [table],
  );
  return rows.map((r) => r['name'] as String).toSet();
}

/// 索引的列顺序（PRAGMA index_info 按索引内序号返回）
Future<List<String>> _indexColumns(Database db, String index) async {
  final rows = await db.rawQuery('PRAGMA index_info($index)');
  return rows.map((r) => r['name'] as String).toList();
}

Future<Map<String, Object?>> _row(Database db, String id) async {
  final rows =
      await db.query('change_records', where: 'id = ?', whereArgs: [id]);
  return rows.single;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Database db;

  setUp(() async {
    db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(singleInstance: false),
    );
  });

  tearDown(() async {
    await db.close();
  });

  /// 建 v17 形态的表并插入两条旧行：一条已回滚、一条未回滚
  Future<void> createV17WithRows() async {
    await db.execute(_v17ChangeRecordsDdl);
    await db.insert('change_records', {
      'id': 'old-done',
      'hostId': 'web-01',
      'command': 'sudo apt install nginx',
      'type': 'install',
      'rollbackCommand': 'sudo apt remove nginx',
      'rollbackDescription': '可自动回滚',
      'localRestoreFrom': null,
      'localRestoreTo': null,
      'timestamp': 1700000000000,
      'success': 1,
      'username': 'root',
      'conversationId': 'conv-old',
      'rolledBack': 1,
      'taskId': 'task-old',
      'checkpointId': 'ckpt-old',
      'planId': 'plan-old',
    });
    await db.insert('change_records', {
      'id': 'old-open',
      'hostId': 'web-02',
      'command': 'systemctl restart app',
      'type': 'restartService',
      'rollbackCommand': null,
      'rollbackDescription': null,
      'timestamp': 1700000060000,
      'success': 1,
      'username': null,
      'conversationId': null,
      'rolledBack': 0,
      'taskId': null,
      'checkpointId': null,
      'planId': null,
    });
  }

  test('v17 → v18：补齐 10 个新列，旧 rolledBack=1 行回填 success，未回滚行保持 null',
      () async {
    await createV17WithRows();
    // 前置：v17 表确实还没有任何新列
    expect(
      (await _columns(db, 'change_records')).intersection(_v18NewColumns.toSet()),
      isEmpty,
    );

    await DbInit.migrateSchemaForTesting(db, 17, 18);

    final cols = await _columns(db, 'change_records');
    final missing = _v18NewColumns.where((c) => !cols.contains(c)).toList();
    expect(missing, isEmpty, reason: '迁移漏加列: $missing');
    // 旧列一个都不能少
    expect(
      cols.containsAll({
        'id',
        'hostId',
        'command',
        'type',
        'rollbackCommand',
        'rollbackDescription',
        'localRestoreFrom',
        'localRestoreTo',
        'timestamp',
        'success',
        'username',
        'conversationId',
        'rolledBack',
        'taskId',
        'checkpointId',
        'planId',
      }),
      isTrue,
      reason: '迁移只允许追加列，不能动旧列',
    );

    final done = await _row(db, 'old-done');
    final open = await _row(db, 'old-open');

    expect(done['rollbackStatus'], 'success',
        reason: '旧 rolledBack=1 的行映射成 success，保证 effective 口径统一');
    expect(open['rollbackStatus'], isNull,
        reason: '未回滚的旧行保持 null（未尝试），不能编一个结果');

    // 旧列数据原样保留
    expect(done['hostId'], 'web-01');
    expect(done['command'], 'sudo apt install nginx');
    expect(done['type'], 'install');
    expect(done['rollbackCommand'], 'sudo apt remove nginx');
    expect(done['rollbackDescription'], '可自动回滚');
    expect(done['timestamp'], 1700000000000);
    expect(done['success'], 1);
    expect(done['username'], 'root');
    expect(done['conversationId'], 'conv-old');
    expect(done['rolledBack'], 1);
    expect(done['taskId'], 'task-old');
    expect(done['checkpointId'], 'ckpt-old');
    expect(done['planId'], 'plan-old');
    expect(open['hostId'], 'web-02');
    expect(open['command'], 'systemctl restart app');
    expect(open['type'], 'restartService');
    expect(open['timestamp'], 1700000060000);
    expect(open['success'], 1);
    expect(open['rolledBack'], 0);
    expect(open['rollbackCommand'], isNull);

    // 其余新列对旧行一律留 null（未知，不伪造）
    for (final col in [
      'source',
      'targets',
      'exitCode',
      'durationMs',
      'outputExcerpt',
      'diffAdditions',
      'diffDeletions',
      'rollbackAt',
      'rollbackError',
    ]) {
      expect(done[col], isNull, reason: 'old-done.$col 旧行应为 null');
      expect(open[col], isNull, reason: 'old-open.$col 旧行应为 null');
    }
  });

  test('重复执行 v17 → v18 幂等：不报 duplicate column，不覆盖已有回滚状态', () async {
    await createV17WithRows();
    await DbInit.migrateSchemaForTesting(db, 17, 18);

    // 第一次迁移之后，新代码已经写下真实结果（或用户手工改过库）：
    await db.update('change_records', {'rollbackStatus': 'failed'},
        where: 'id = ?', whereArgs: ['old-done']);
    await db.update(
        'change_records',
        {'rolledBack': 1, 'rollbackStatus': 'skippedUserModified'},
        where: 'id = ?',
        whereArgs: ['old-open']);

    // 再次迁移（例如降级安装后又被升级回来）：不能重复加列报错，也不能覆盖
    await DbInit.migrateSchemaForTesting(db, 17, 18);

    expect((await _row(db, 'old-done'))['rollbackStatus'], 'failed',
        reason: '已有结构化状态的行不能被回填成 success');
    expect((await _row(db, 'old-open'))['rollbackStatus'],
        'skippedUserModified',
        reason: '回填条件必须带 rollbackStatus IS NULL');
    final cols = await _columns(db, 'change_records');
    expect(_v18NewColumns.every(cols.contains), isTrue);
  });

  test('再次执行也不把未回滚的旧行改掉（回填只补 null）', () async {
    await createV17WithRows();
    await DbInit.migrateSchemaForTesting(db, 17, 18);
    await DbInit.migrateSchemaForTesting(db, 17, 18);

    expect((await _row(db, 'old-open'))['rollbackStatus'], isNull);
    expect((await _row(db, 'old-open'))['rolledBack'], 0);
    expect((await _row(db, 'old-done'))['rollbackStatus'], 'success');
    expect(await db.query('change_records'), hasLength(2),
        reason: '迁移不能增删行');
  });

  test('change_records 表不存在时（空库 / 极老合成库）迁移不报错也不建表', () async {
    expect(await _columns(db, 'change_records'), isEmpty);

    await expectLater(DbInit.migrateSchemaForTesting(db, 17, 18), completes);

    expect(await _columns(db, 'change_records'), isEmpty,
        reason: '迁移只补列，不负责建 change_records');
  });

  test('生产建表 createSchemaForTesting 与迁移后的列集合一致（10 个新列都在）', () async {
    await DbInit.createSchemaForTesting(db);

    final cols = await _columns(db, 'change_records');
    for (final col in _v18NewColumns) {
      expect(cols, contains(col), reason: '生产建表缺列: $col');
    }
  });

  // ─────────────────────────────────────────────────────────────
  // v18 → v19：两个复合索引（分页 / 主机聚合 / 任务步骤的 SQL 支撑）
  // ─────────────────────────────────────────────────────────────
  group('v18 → v19 复合索引', () {
    Future<void> createV18WithRow() async {
      await db.execute(_v18ChangeRecordsDdl);
      await db.insert('change_records', {
        'id': 'v18-1',
        'hostId': 'web-01',
        'command': 'sudo apt install nginx',
        'type': 'install',
        'timestamp': 1700000000000,
        'success': 1,
        'conversationId': 'conv-v18',
        'rolledBack': 0,
      });
    }

    test('v18 旧表没有两个复合索引 → 迁移后补建，列顺序正确，旧数据不受影响',
        () async {
      await createV18WithRow();
      final before = await _indexes(db, 'change_records');
      expect(before.intersection(_v19CompositeIndexes.keys.toSet()), isEmpty,
          reason: '前置：v18 形态的旧表还没有 v19 索引');

      await DbInit.migrateSchemaForTesting(db, 18, 19);

      final after = await _indexes(db, 'change_records');
      expect(after.containsAll(_v19CompositeIndexes.keys), isTrue,
          reason: '迁移漏建索引: ${_v19CompositeIndexes.keys.where((i) => !after.contains(i))}');
      // 列顺序必须与查询的 WHERE/ORDER BY 前缀一致，否则复合索引无法被用上
      for (final e in _v19CompositeIndexes.entries) {
        expect(await _indexColumns(db, e.key), e.value, reason: e.key);
      }
      // 旧行原样保留
      final row = (await db.query('change_records', where: 'id = ?', whereArgs: ['v18-1'])).single;
      expect(row['command'], 'sudo apt install nginx');
      expect(row['conversationId'], 'conv-v18');
      expect(row['rolledBack'], 0);
    });

    test('重复执行 v18 → v19 幂等：不报索引已存在，索引集合不膨胀', () async {
      await createV18WithRow();
      await DbInit.migrateSchemaForTesting(db, 18, 19);
      final once = await _indexes(db, 'change_records');

      // 重复执行（例如降级安装后又被升级回来）
      await expectLater(
          DbInit.migrateSchemaForTesting(db, 18, 19), completes);
      await expectLater(
          DbInit.migrateSchemaForTesting(db, 18, 19), completes);

      expect(await _indexes(db, 'change_records'), once);
      expect(once.containsAll(_v19CompositeIndexes.keys), isTrue);
    });

    test('同名索引已存在（手工建过 / 半迁移库）时迁移不报错', () async {
      await createV18WithRow();
      await db.execute('CREATE INDEX idx_change_records_host_timestamp '
          'ON change_records(hostId, timestamp)');

      await expectLater(
          DbInit.migrateSchemaForTesting(db, 18, 19), completes);

      final after = await _indexes(db, 'change_records');
      expect(after.containsAll(_v19CompositeIndexes.keys), isTrue);
    });

    test('change_records 表不存在时 v18 → v19 不报错也不建索引', () async {
      expect(await _columns(db, 'change_records'), isEmpty);

      await expectLater(
          DbInit.migrateSchemaForTesting(db, 18, 19), completes);

      expect(await _indexes(db, 'change_records'), isEmpty,
          reason: '表都没有时只跳过，不能凭空建出一个索引');
    });

    test('v17 直接升到 v19：v18 新列与 v19 复合索引一次补齐', () async {
      await db.execute(_v17ChangeRecordsDdl);

      await DbInit.migrateSchemaForTesting(db, 17, 19);

      final cols = await _columns(db, 'change_records');
      expect(_v18NewColumns.every(cols.contains), isTrue);
      final indexes = await _indexes(db, 'change_records');
      expect(indexes.containsAll(_v19CompositeIndexes.keys), isTrue);
    });

    test('生产建表 createSchemaForTesting 建出的库含两个复合索引，且与迁移结果一致',
        () async {
      await DbInit.createSchemaForTesting(db);

      final created = await _indexes(db, 'change_records');
      expect(created, {
        'idx_change_records_hostId',
        'idx_change_records_timestamp',
        'idx_change_records_taskId',
        ..._v19CompositeIndexes.keys,
      });
      for (final e in _v19CompositeIndexes.entries) {
        expect(await _indexColumns(db, e.key), e.value, reason: e.key);
      }
    });
  });
}
