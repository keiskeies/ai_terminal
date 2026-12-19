// 变更台账保留期裁剪（ChangeRecordsDao.pruneExpired）：
// 超期行必须先按月导出 NDJSON、落盘成功后才删除；导出失败一条都不删。
//
// 防的回归：
// - 先删后导出 / 导出失败仍删 → 证据凭空丢失；
// - 导出文件名不按月分组或把同月多轮导出覆盖写 → 历史归档缺行；
// - 本机还原记录被当普通超期行删掉 → 回收站里仍留在磁盘上的备份变无主；
// - 单轮不设上限 → 启动时一次性导出/删除海量行造成 I/O 峰值。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:ai_terminal/core/db_init.dart';
import 'package:ai_terminal/core/secret_redactor.dart';
import 'package:ai_terminal/services/daos.dart';

int _ms(DateTime t) => t.millisecondsSinceEpoch;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Database db;
  late Directory tempDir;
  late Directory exportDir;

  setUp(() async {
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath,
        options: OpenDatabaseOptions(singleInstance: false));
    await DbInit.createSchemaForTesting(db);
    ChangeRecordsDao.databaseOverride = db;

    // 每个测试独立临时目录作为导出落点；exportDir 本身不预建，由裁剪逻辑按需创建
    tempDir = Directory.systemTemp.createTempSync('ai_ledger_prune_');
    exportDir = Directory('${tempDir.path}/export');

    ChangeRecordsDao.retention = const Duration(days: 90);
    ChangeRecordsDao.exportDirOverride = exportDir;
    ChangeRecordsDao.lastExportPath = null;
    ChangeRecordsDao.exportNoticePending = false;
  });

  tearDown(() async {
    ChangeRecordsDao.databaseOverride = null;
    ChangeRecordsDao.exportDirOverride = null;
    ChangeRecordsDao.retention = const Duration(days: 90);
    ChangeRecordsDao.lastExportPath = null;
    ChangeRecordsDao.exportNoticePending = false;
    await db.close();
    try {
      tempDir.deleteSync(recursive: true);
    } catch (_) {
      // 临时目录清理失败不影响断言结果
    }
  });

  /// 批量插入台账行（只给最小必填列 + 覆盖项），避免逐条 upsert 的开销
  Future<void> seed(List<Map<String, Object?>> rows) async {
    final batch = db.batch();
    for (final row in rows) {
      batch.insert('change_records', {
        'hostId': 'web-01',
        'command': 'echo x > /tmp/x',
        'type': 'other',
        'success': 1,
        'rolledBack': 0,
        ...row,
      });
    }
    await batch.commit(noResult: true);
  }

  List<Map<String, dynamic>> readNdjson(String name) => File(
        '${exportDir.path}/$name',
      )
          .readAsLinesSync()
          .where((l) => l.trim().isNotEmpty)
          .map((l) => jsonDecode(l) as Map<String, dynamic>)
          .toList();

  test('超期行先按月导出 NDJSON 再删除；返回删除条数，lastExportPath / exportNoticePending 置位',
      () async {
    final now = DateTime(2026, 12, 19, 12);
    final cutoff = now.subtract(ChangeRecordsDao.retention); // 2026-09-20 12:00

    await seed([
      {'id': 'expired-jul', 'timestamp': _ms(DateTime(2026, 7, 15, 8))},
      {'id': 'expired-aug1', 'timestamp': _ms(DateTime(2026, 8, 3, 9, 30))},
      {
        'id': 'expired-aug2',
        'timestamp': _ms(DateTime(2026, 8, 20, 23, 59, 59)),
      },
      {
        'id': 'fresh',
        'hostId': 'web-02',
        'command': 'apt install nginx',
        'type': 'install',
        'timestamp': _ms(DateTime(2026, 11, 1, 10)),
      },
      // 恰好等于截止线：timestamp < cutoff 不成立 → 不算超期
      {'id': 'boundary', 'timestamp': _ms(cutoff)},
    ]);
    final before = {
      for (final r in await db.query('change_records'))
        r['id'] as String: Map<String, Object?>.from(r),
    };

    final removed = await ChangeRecordsDao.pruneExpired(now: now);

    expect(removed, 3);
    final remaining =
        (await ChangeRecordsDao.getAll()).map((r) => r.id).toSet();
    expect(remaining, {'fresh', 'boundary'},
        reason: '只删 timestamp < cutoff 的行，保留期内与边界行不动');

    expect(ChangeRecordsDao.lastExportPath, exportDir.path);
    expect(ChangeRecordsDao.exportNoticePending, isTrue,
        reason: '有新导出就要提示用户');

    final files = exportDir
        .listSync()
        .whereType<File>()
        .map((f) => f.uri.pathSegments.last)
        .toSet();
    expect(files, {'change-2026-07.ndjson', 'change-2026-08.ndjson'},
        reason: '按记录时间所属月份分文件，不能把不同月份混进同一个文件');

    final jul = readNdjson('change-2026-07.ndjson');
    expect(jul, hasLength(1));
    expect(jul.single, before['expired-jul'],
        reason: '每行 JSON 必须与原行全部字段一致（含 id/hostId/command/时间戳等）');
    expect(jul.single.keys.toSet(), before['expired-jul']!.keys.toSet(),
        reason: '导出的是整行而不是摘要');

    final aug = readNdjson('change-2026-08.ndjson');
    expect(aug.map((r) => r['id']).toList(), ['expired-aug1', 'expired-aug2'],
        reason: '同月多行按 timestamp ASC 写入');
    expect(aug[0], before['expired-aug1']);
    expect(aug[1], before['expired-aug2']);
  });

  test('保留期内（含恰好等于截止线）不删：返回 0，不创建导出目录、不置提示', () async {
    final now = DateTime(2026, 12, 19, 12);
    final cutoff = now.subtract(ChangeRecordsDao.retention);

    await seed([
      {
        'id': 'fresh',
        'timestamp': _ms(cutoff.add(const Duration(seconds: 1))),
      },
      {'id': 'boundary', 'timestamp': _ms(cutoff)},
    ]);

    final removed = await ChangeRecordsDao.pruneExpired(now: now);

    expect(removed, 0);
    expect((await ChangeRecordsDao.getAll()).map((r) => r.id).toSet(),
        {'fresh', 'boundary'});
    expect(exportDir.existsSync(), isFalse,
        reason: '没有超期行就不该创建导出目录或写空文件');
    expect(ChangeRecordsDao.lastExportPath, isNull);
    expect(ChangeRecordsDao.exportNoticePending, isFalse);
  });

  test('本机还原记录（localRestoreFrom 非空）超期也不删；localRestoreFrom 为空串按普通行处理',
      () async {
    final now = DateTime(2026, 12, 19, 12);
    final old = DateTime(2026, 7, 1, 8);

    await seed([
      {
        'id': 'local-keep',
        'timestamp': _ms(old),
        'command': 'local_file_delete /home/u/a',
        'localRestoreFrom': '/home/u/a.bak',
        'localRestoreTo': '/home/u/a',
      },
      {
        'id': 'normal-drop',
        'timestamp': _ms(old.add(const Duration(minutes: 1))),
      },
      {
        'id': 'empty-local',
        'timestamp': _ms(old.add(const Duration(minutes: 2))),
        'localRestoreFrom': '',
        'localRestoreTo': '',
      },
    ]);

    final removed = await ChangeRecordsDao.pruneExpired(now: now);

    expect(removed, 2);
    expect((await ChangeRecordsDao.getAll()).map((r) => r.id).toList(),
        ['local-keep'],
        reason: '回收站反查依赖 localRestoreFrom，超期也不能删');

    final exported = readNdjson('change-2026-07.ndjson')
        .map((r) => r['id'])
        .toList();
    expect(exported, ['normal-drop', 'empty-local'],
        reason: '保留的本机还原行不导出；空串等同 null，照常导出并裁剪');
    expect(exported, isNot(contains('local-keep')));
  });

  test('导出失败（导出路径不可创建）：一条都不删，返回 0，不置导出状态', () async {
    final now = DateTime(2026, 12, 19, 12);
    await seed([
      {'id': 'exp-1', 'timestamp': _ms(DateTime(2026, 7, 1, 8))},
      {'id': 'exp-2', 'timestamp': _ms(DateTime(2026, 7, 2, 8))},
    ]);

    // 导出目录指向一个已存在的普通文件：无法作为目录创建/写入
    final blocker = File('${tempDir.path}/not_a_dir')
      ..writeAsStringSync('blocker');
    ChangeRecordsDao.exportDirOverride = Directory(blocker.path);

    final removed = await ChangeRecordsDao.pruneExpired(now: now);

    expect(removed, 0, reason: '导出没落盘就不能删行，否则证据凭空丢失');
    final ids = (await ChangeRecordsDao.getAll()).map((r) => r.id).toSet();
    expect(ids, {'exp-1', 'exp-2'}, reason: '失败时不裁剪任何一行');
    expect(ChangeRecordsDao.lastExportPath, isNull);
    expect(ChangeRecordsDao.exportNoticePending, isFalse,
        reason: '没有成功导出就不该向用户提示导出完成');
    expect(blocker.readAsStringSync(), 'blocker',
        reason: '不能把作为路障的普通文件写坏');
  });

  test('单轮最多裁剪 maxTrimPerRun 条；下一轮继续裁；同月导出文件按追加写', () async {
    final now = DateTime(2026, 12, 19, 12);
    final start = DateTime(2026, 8, 10); // 远超 90 天，且 2001 秒跨度都在 2026-08 内
    const total = ChangeRecordsDao.maxTrimPerRun + 1;

    String idOf(int i) => 'bulk-${i.toString().padLeft(4, '0')}';

    final batch = db.batch();
    for (var i = 0; i < total; i++) {
      batch.insert('change_records', {
        'id': idOf(i),
        'hostId': 'web-01',
        'command': 'echo $i > /tmp/$i',
        'type': 'other',
        'timestamp': _ms(start.add(Duration(seconds: i))),
        'success': 1,
        'rolledBack': 0,
      });
    }
    await batch.commit(noResult: true);
    // 未超期行：裁剪两轮都不应波及
    await seed([
      {
        'id': 'fresh',
        'timestamp': _ms(now.subtract(const Duration(days: 1))),
      },
    ]);

    Future<Set<String>> remainingIds() async =>
        (await db.rawQuery('SELECT id FROM change_records'))
            .map((r) => r['id'] as String)
            .toSet();

    final exportFile = File('${exportDir.path}/change-2026-08.ndjson');

    // 第一轮：按 timestamp ASC 取最早的 maxTrimPerRun 条
    final first = await ChangeRecordsDao.pruneExpired(now: now);
    expect(first, ChangeRecordsDao.maxTrimPerRun,
        reason: '单轮上限护住启动 I/O 峰值');
    expect(await remainingIds(), {idOf(2000), 'fresh'},
        reason: '只删最早 2000 条，第 2001 条超期行留待下一轮');
    final firstLines = exportFile.readAsLinesSync();
    expect(firstLines, hasLength(ChangeRecordsDao.maxTrimPerRun));
    expect((jsonDecode(firstLines.first) as Map)['id'], idOf(0));
    expect((jsonDecode(firstLines.last) as Map)['id'], idOf(1999));
    expect(ChangeRecordsDao.lastExportPath, exportDir.path);
    expect(ChangeRecordsDao.exportNoticePending, isTrue);

    // 第二轮：裁掉剩下的 1 条超期行；同月追加，不能覆盖第一轮的 2000 行
    final second = await ChangeRecordsDao.pruneExpired(now: now);
    expect(second, 1);
    expect(await remainingIds(), {'fresh'});
    final allLines = exportFile.readAsLinesSync();
    expect(allLines, hasLength(2001),
        reason: '同月 NDJSON 必须 append，重复运行不能把上一轮导出截断');
    expect((jsonDecode(allLines.last) as Map)['id'], idOf(2000));

    // 第三轮：已无超期行 → 0，不再写文件
    expect(await ChangeRecordsDao.pruneExpired(now: now), 0);
    expect(exportFile.readAsLinesSync(), hasLength(2001));
  });

  test('retention 可配置：缩短保留期后原本保留的行也先导出再裁剪', () async {
    final now = DateTime(2026, 12, 19, 12);
    ChangeRecordsDao.retention = const Duration(days: 7);
    await seed([
      {
        'id': 'ten-days-ago',
        'timestamp': _ms(now.subtract(const Duration(days: 10))),
      },
      {
        'id': 'three-days-ago',
        'timestamp': _ms(now.subtract(const Duration(days: 3))),
      },
    ]);

    final removed = await ChangeRecordsDao.pruneExpired(now: now);

    expect(removed, 1, reason: '10 天前 > 7 天保留期；3 天前仍在保留期内');
    final left = await ChangeRecordsDao.getAll();
    expect(left.single.id, 'three-days-ago');
    expect(left.single.rollbackStatus, isNull);

    final files = exportDir
        .listSync()
        .whereType<File>()
        .map((f) => f.uri.pathSegments.last)
        .toList();
    expect(files, ['change-2026-12.ndjson']);
    final exported = readNdjson('change-2026-12.ndjson');
    expect(exported.single['id'], 'ten-days-ago');
    expect(exported.single['rolledBack'], 0,
        reason: '导出原始列值（未转换的存储形态）');
  });

  test('导出文件脱敏：命令/回滚命令里的凭据与敏感命令输出不落明文', () async {
    final now = DateTime(2026, 12, 19, 12);
    await seed([
      {
        'id': 'cred-cmd',
        'command': 'mysql -uroot -pS3cretPA55 -h db.local',
        'rollbackCommand':
            'curl -H "Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.abcdefghijklmnop" https://api.local',
        'rollbackDescription': 'mysql -pAnotherPass restore',
        'outputExcerpt': 'error at password=leakedValue',
        'targets': jsonEncode([
          'ssh://deploy:TopSecretPa55@10.0.0.11',
          'web-01',
          'https://app.local/?token=tok_live_1234567890',
        ]),
        'timestamp': _ms(DateTime(2026, 8, 1, 10)),
      },
      {
        'id': 'secret-output',
        'command': 'cat ~/.aws/credentials',
        'outputExcerpt': '[default]\naws_access_key_id = AKIAIOSFODNN7EXAMPLE',
        'timestamp': _ms(DateTime(2026, 8, 2, 10)),
      },
    ]);

    final removed = await ChangeRecordsDao.pruneExpired(now: now);
    expect(removed, 2);

    final raw = File('${exportDir.path}/change-2026-08.ndjson').readAsStringSync();
    expect(raw, isNot(contains('S3cretPA55')));
    expect(raw, isNot(contains('AnotherPass')));
    expect(raw, isNot(contains('eyJhbGciOiJIUzI1NiJ9')));
    expect(raw, isNot(contains('leakedValue')));
    expect(raw, isNot(contains('AKIAIOSFODNN7EXAMPLE')));
    expect(raw, isNot(contains('TopSecretPa55')));
    expect(raw, isNot(contains('tok_live_1234567890')));

    final rows = readNdjson('change-2026-08.ndjson');
    final byId = {for (final r in rows) r['id'] as String: r};
    expect(byId['cred-cmd']!['command'], 'mysql -uroot -p*** -h db.local');
    expect(byId['cred-cmd']!['rollbackCommand'], contains('Authorization: ***'));
    expect(byId['cred-cmd']!['rollbackCommand'], endsWith('https://api.local'),
        reason: '只抹掉凭据，命令结构保留可读');
    expect(byId['cred-cmd']!['rollbackDescription'], 'mysql -p*** restore');
    expect(byId['cred-cmd']!['outputExcerpt'], contains('password=***'));
    expect(byId['secret-output']!['outputExcerpt'] as String,
        startsWith(SecretRedactor.suppressedPrefix),
        reason: '敏感命令的整段输出只留长度+指纹，不留任何片段');
    final targetList =
        (jsonDecode(byId['cred-cmd']!['targets'] as String) as List)
            .cast<String>();
    expect(targetList, [
      'ssh://deploy:***@10.0.0.11',
      'web-01',
      'https://app.local/?token=***',
    ], reason: 'targets 里的 URL 凭据与 user:pass 也必须脱敏，普通主机名保持不变');
  });

  test('导出幂等：写盘成功但删除失败后重跑，不重复追加已导出的行', () async {
    final now = DateTime(2026, 12, 19, 12);
    await seed([
      {'id': 'retry-1', 'timestamp': _ms(DateTime(2026, 8, 1, 10))},
      {'id': 'retry-2', 'timestamp': _ms(DateTime(2026, 8, 2, 10))},
      {'id': 'retry-3', 'timestamp': _ms(DateTime(2026, 8, 3, 10))},
    ]);
    // 模拟上一轮已把 retry-1 写进导出文件，但随后删除语句失败（行仍在库里）
    exportDir.createSync(recursive: true);
    File('${exportDir.path}/change-2026-08.ndjson').writeAsStringSync(
        '${jsonEncode({'id': 'retry-1', 'command': 'echo old'})}\n');

    final removed = await ChangeRecordsDao.pruneExpired(now: now);

    expect(removed, 3);
    final lines = File('${exportDir.path}/change-2026-08.ndjson')
        .readAsLinesSync()
        .where((l) => l.trim().isNotEmpty)
        .toList();
    final ids = lines.map((l) => (jsonDecode(l) as Map)['id'] as String).toList();
    expect(ids, ['retry-1', 'retry-2', 'retry-3'],
        reason: '已导出的 id 跳过，缺的行追加；不能把 retry-1 再写一遍');
  });

  test('超过 500 条超期行分块删除：不触发 SQLite 绑定参数上限，单轮全删', () async {
    final now = DateTime(2026, 12, 19, 12);
    const n = 1200; // > 500 分块大小，且 < maxTrimPerRun(2000)
    await seed([
      for (var i = 0; i < n; i++)
        {
          'id': 'bulk-$i',
          'timestamp': _ms(DateTime(2026, 8, 1).add(Duration(seconds: i))),
        },
    ]);

    final removed = await ChangeRecordsDao.pruneExpired(now: now);

    expect(removed, n);
    final countRows = await db.rawQuery('SELECT COUNT(*) AS c FROM change_records');
    expect((countRows.first['c'] as num).toInt(), 0);
    final exported = readNdjson('change-2026-08.ndjson');
    expect(exported, hasLength(n));
    expect(exported.map((r) => r['id']).toSet(), hasLength(n),
        reason: '分块导出/删除后每条恰好一次');
  });

  test('既有导出文件末尾缺换行：追加前补换行，不把旧行与新行粘坏', () async {
    final now = DateTime(2026, 12, 19, 12);
    await seed([
      {'id': 'nonl-1', 'timestamp': _ms(DateTime(2026, 8, 1, 10))},
      {'id': 'nonl-2', 'timestamp': _ms(DateTime(2026, 8, 2, 10))},
    ]);
    exportDir.createSync(recursive: true);
    // 旧内容已导出 nonl-1，且文件末尾没有换行符
    File('${exportDir.path}/change-2026-08.ndjson').writeAsStringSync(
        jsonEncode({'id': 'nonl-1', 'command': 'echo old'}));

    final removed = await ChangeRecordsDao.pruneExpired(now: now);

    expect(removed, 2);
    final lines = File('${exportDir.path}/change-2026-08.ndjson')
        .readAsLinesSync()
        .where((l) => l.trim().isNotEmpty)
        .toList();
    expect(lines, hasLength(2));
    expect(lines.map((l) => (jsonDecode(l) as Map)['id']).toList(),
        ['nonl-1', 'nonl-2'],
        reason: '每行必须是独立可解析的 JSON，不能出现 `}{` 粘连');
  });

  test('全部行已在旧导出文件：幂等跳过且不置导出提示', () async {
    final now = DateTime(2026, 12, 19, 12);
    await seed([
      {'id': 'already-1', 'timestamp': _ms(DateTime(2026, 8, 1, 10))},
    ]);
    exportDir.createSync(recursive: true);
    final file = File('${exportDir.path}/change-2026-08.ndjson');
    final original = '${jsonEncode({'id': 'already-1'})}\n';
    file.writeAsStringSync(original);

    final removed = await ChangeRecordsDao.pruneExpired(now: now);

    expect(removed, 1, reason: '行已安全落盘，仍应继续删除超期行');
    expect(file.readAsStringSync(), original, reason: '不重复追加');
    expect(ChangeRecordsDao.exportNoticePending, isFalse,
        reason: '没有任何新内容写入，不应提示用户"已导出"');
    expect(ChangeRecordsDao.lastExportPath, isNull);
  });

  test('旧文件损坏行里的 id 仍可用于去重（`}{` 粘连）', () async {
    final now = DateTime(2026, 12, 19, 12);
    await seed([
      {'id': 'glued-1', 'timestamp': _ms(DateTime(2026, 8, 1, 10))},
      {'id': 'glued-2', 'timestamp': _ms(DateTime(2026, 8, 2, 10))},
    ]);
    exportDir.createSync(recursive: true);
    final file = File('${exportDir.path}/change-2026-08.ndjson');
    file.writeAsStringSync(
        '${jsonEncode({'id': 'glued-1'})}${jsonEncode({'id': 'glued-2'})}\n');

    final removed = await ChangeRecordsDao.pruneExpired(now: now);

    expect(removed, 2);
    final lines = file
        .readAsLinesSync()
        .where((l) => l.trim().isNotEmpty)
        .toList();
    expect(lines, hasLength(1),
        reason: '两条 id 都已在损坏行里，不应再追加重复内容');
  });
}
