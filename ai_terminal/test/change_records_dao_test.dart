// 变更台账 DAO（v18 新列）的真实 sqlite 往返与老库容错测试。
//
// 建表复用生产 `DbInit.createSchemaForTesting`：手抄 DDL 会在 schema 加列时
// 静默落后，让 DAO 写一个不存在的列。
//
// 防的回归：
// - 新字段只在缓存对象上，没真的落库 / 读回时丢了枚举或 List 类型；
// - 老版本写入的行（新列为 null）或手工改坏的库（非法枚举 / 坏 JSON）
//   让整张台账页一读就抛异常。
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:ai_terminal/core/db_init.dart';
import 'package:ai_terminal/models/change_record.dart';
import 'package:ai_terminal/services/daos.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Database db;

  setUp(() async {
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    await DbInit.createSchemaForTesting(db);
    ChangeRecordsDao.databaseOverride = db;
  });

  tearDown(() async {
    ChangeRecordsDao.databaseOverride = null;
    await db.close();
  });

  /// 绕过 DAO 直接插一行：模拟老版本写入的行，或手工改库留下的数据。
  Future<void> insertRow(Map<String, Object?> row) async {
    await db.insert('change_records', {
      'hostId': 'web-01',
      'command': 'apt install nginx',
      'type': 'install',
      'timestamp': DateTime(2026, 12, 1, 10).millisecondsSinceEpoch,
      'success': 1,
      'rolledBack': 0,
      ...row,
    });
  }

  test('全字段往返：upsert → getById / getAll 读回一致（含 targets List、枚举、毫秒时间）',
      () async {
    final ts = DateTime.fromMillisecondsSinceEpoch(1764559800123);
    final at = DateTime.fromMillisecondsSinceEpoch(1764559900456);
    final record = ChangeRecord(
      id: 'full-1',
      hostId: 'web-01',
      command: 'file_patch /etc/nginx/nginx.conf',
      type: ChangeType.fileOperation,
      rollbackCommand: 'cp /var/backups/nginx.conf /etc/nginx/nginx.conf',
      rollbackDescription: '本机文件还原',
      localRestoreFrom: '/var/backups/nginx.conf.bak',
      localRestoreTo: '/etc/nginx/nginx.conf',
      source: 'file_patch',
      targets: ['/etc/nginx/nginx.conf', '/etc/nginx/conf.d/a.conf'],
      exitCode: 1,
      durationMs: 842,
      outputExcerpt: 'hunk applied …',
      diffAdditions: 12,
      diffDeletions: 4,
      rollbackStatus: ChangeRollbackStatus.failed,
      rollbackAt: at,
      rollbackError: '磁盘已满',
      timestamp: ts,
      success: false,
      username: 'deploy',
      conversationId: 'conv-1',
      taskId: 'task-1',
      checkpointId: 'cp-1',
      planId: 'plan-1',
    );

    await ChangeRecordsDao.upsert(record);

    // 全量缓存已移除：读取必须真的走 SQL，从库里读回刚写入的行
    final got = await ChangeRecordsDao.getById('full-1');
    expect(got, isNotNull);
    expect(got!.hostId, 'web-01');
    expect(got.command, 'file_patch /etc/nginx/nginx.conf');
    expect(got.type, ChangeType.fileOperation);
    expect(got.rollbackCommand,
        'cp /var/backups/nginx.conf /etc/nginx/nginx.conf');
    expect(got.rollbackDescription, '本机文件还原');
    expect(got.localRestoreFrom, '/var/backups/nginx.conf.bak');
    expect(got.localRestoreTo, '/etc/nginx/nginx.conf');
    expect(got.source, 'file_patch');
    expect(got.targets,
        ['/etc/nginx/nginx.conf', '/etc/nginx/conf.d/a.conf'],
        reason: 'targets 以 JSON 落库，读回必须是 List<String>');
    expect(got.exitCode, 1);
    expect(got.durationMs, 842);
    expect(got.outputExcerpt, 'hunk applied …');
    expect(got.diffAdditions, 12);
    expect(got.diffDeletions, 4);
    expect(got.rollbackStatus, ChangeRollbackStatus.failed);
    expect(got.rollbackAt, at, reason: '时间按毫秒往返');
    expect(got.rollbackError, '磁盘已满');
    expect(got.timestamp, ts);
    expect(got.success, isFalse);
    expect(got.username, 'deploy');
    expect(got.conversationId, 'conv-1');
    expect(got.rolledBack, isFalse, reason: 'failed 的兼容镜像必须为 false');
    expect(got.taskId, 'task-1');
    expect(got.checkpointId, 'cp-1');
    expect(got.planId, 'plan-1');

    // getAll 与 getById 口径一致
    final all = await ChangeRecordsDao.getAll();
    expect(all, hasLength(1));
    expect(all.single.targets,
        ['/etc/nginx/nginx.conf', '/etc/nginx/conf.d/a.conf']);

    // 原始行：确认列名与存储形态
    final row = (await db.query('change_records', where: 'id = ?', whereArgs: ['full-1'])).single;
    expect(row['targets'], '["/etc/nginx/nginx.conf","/etc/nginx/conf.d/a.conf"]');
    expect(row['rollbackStatus'], 'failed');
    expect(row['rollbackAt'], at.millisecondsSinceEpoch);
    expect(row['rolledBack'], 0);
  });

  test('success 状态往返：rolledBack 镜像列与结构化状态保持一致', () async {
    final ts = DateTime(2026, 12, 1, 10);
    final at = DateTime(2026, 12, 1, 10, 5);
    await ChangeRecordsDao.upsert(ChangeRecord(
      id: 'ok-1',
      hostId: 'web-01',
      command: 'rm -rf /tmp/build',
      type: ChangeType.fileOperation,
      rollbackStatus: ChangeRollbackStatus.success,
      rollbackAt: at,
      timestamp: ts,
      success: true,
    ));

    final row = (await db.query('change_records',
            where: 'id = ?', whereArgs: ['ok-1']))
        .single;
    expect(row['rollbackStatus'], 'success');
    expect(row['rolledBack'], 1, reason: '兼容镜像列必须与结构化状态一致');

    final got = (await ChangeRecordsDao.getById('ok-1'))!;
    expect(got.rollbackStatus, ChangeRollbackStatus.success);
    expect(got.rolledBack, isTrue);
    expect(got.effectiveRollbackStatus, ChangeRollbackStatus.success);
    expect(got.hasRollbackOutcome, isTrue);
    expect(got.rollbackAt, at);
  });

  test('旧行容错：只含旧列（新列为 null）的行读回不崩，新字段为 null，effective 为 none',
      () async {
    final ts = DateTime(2026, 11, 1, 9).millisecondsSinceEpoch;
    await insertRow({
      'id': 'legacy-1',
      'command': 'sudo apt install nginx',
      'rollbackCommand': 'sudo apt remove nginx',
      'timestamp': ts,
      'username': 'root',
      'taskId': 'task-old',
    });

    final got = (await ChangeRecordsDao.getAll()).single;

    expect(got.id, 'legacy-1');
    expect(got.command, 'sudo apt install nginx');
    expect(got.type, ChangeType.install);
    expect(got.rollbackCommand, 'sudo apt remove nginx');
    expect(got.username, 'root');
    expect(got.taskId, 'task-old');
    expect(got.timestamp.millisecondsSinceEpoch, ts);
    expect(got.success, isTrue);

    // 新列全部为 null（未知）—— 按"无该项信息"降级，不伪造
    expect(got.source, isNull);
    expect(got.hasUnknownSource, isTrue);
    expect(got.targets, isNull);
    expect(got.exitCode, isNull);
    expect(got.durationMs, isNull);
    expect(got.outputExcerpt, isNull);
    expect(got.diffAdditions, isNull);
    expect(got.diffDeletions, isNull);
    expect(got.rollbackStatus, isNull);
    expect(got.rollbackAt, isNull);
    expect(got.rollbackError, isNull);
    expect(got.rolledBack, isFalse);
    expect(got.effectiveRollbackStatus, ChangeRollbackStatus.none);
    expect(got.hasRollbackOutcome, isFalse);
  });

  test('旧行 rolledBack=1 且 rollbackStatus 为 null：读回 rolledBack=true / effective=success',
      () async {
    await insertRow({
      'id': 'legacy-rb',
      'rolledBack': 1,
      'timestamp': DateTime(2026, 11, 2).millisecondsSinceEpoch,
    });

    final got = (await ChangeRecordsDao.getAll()).single;

    expect(got.rollbackStatus, isNull,
        reason: '读取层不伪造结构化结果：旧行仍按旧列兜底');
    expect(got.rolledBack, isTrue);
    expect(got.effectiveRollbackStatus, ChangeRollbackStatus.success);
    expect(got.hasRollbackOutcome, isTrue);
  });

  test('rollbackStatus=success 但 rolledBack 列为 0：读回 rolledBack=true（按口径取或）',
      () async {
    await insertRow({
      'id': 'status-only',
      'rolledBack': 0,
      'rollbackStatus': 'success',
      'rollbackAt': DateTime(2026, 11, 3).millisecondsSinceEpoch,
    });

    final got = (await ChangeRecordsDao.getAll()).single;

    expect(got.rollbackStatus, ChangeRollbackStatus.success);
    expect(got.rolledBack, isTrue,
        reason: '口径是 (rollbackStatus == success) || 旧列 == 1');
    expect(got.effectiveRollbackStatus, ChangeRollbackStatus.success);
    expect(got.rollbackAt, DateTime(2026, 11, 3));
  });

  test('未知 rollbackStatus 字符串（降级安装 / 手工改库）：容错为 null，不抛 StateError',
      () async {
    await insertRow({
      'id': 'bogus-status',
      'rollbackStatus': 'bogus',
      'rolledBack': 0,
    });

    final got = (await ChangeRecordsDao.getAll()).single;

    expect(got.rollbackStatus, isNull);
    expect(got.effectiveRollbackStatus, ChangeRollbackStatus.none);
    expect(got.hasRollbackOutcome, isFalse);
    expect(got.rolledBack, isFalse);
  });

  test('损坏的 targets JSON 容错为 null，不影响该行其它字段', () async {
    await insertRow({
      'id': 'bad-targets',
      'targets': 'not-json',
      'source': 'file_patch',
      'command': 'file_patch /etc/a',
    });
    await insertRow({'id': 'obj-targets', 'targets': '{"a":1}'});
    await insertRow({
      'id': 'mixed-targets',
      'targets': '["/etc/a", 1, "", "/etc/b"]',
    });
    await insertRow({'id': 'empty-targets', 'targets': ''});

    final all = await ChangeRecordsDao.getAll();
    final byId = {for (final r in all) r.id: r};

    expect(byId['bad-targets']!.targets, isNull,
        reason: '坏 JSON 不能让整行读取抛异常把台账页打崩');
    expect(byId['bad-targets']!.source, 'file_patch');
    expect(byId['bad-targets']!.command, 'file_patch /etc/a');
    expect(byId['obj-targets']!.targets, isNull, reason: '非数组 JSON 视为无目标');
    expect(byId['mixed-targets']!.targets, ['/etc/a', '/etc/b'],
        reason: '非字符串与空串条目被跳过');
    expect(byId['empty-targets']!.targets, isNull);
  });

  // ─────────────────────────────────────────────────────────────
  // SQL 过滤 / 分页 / 主机聚合 / 任务步骤（v19：去全量内存缓存）
  // ─────────────────────────────────────────────────────────────
  group('ChangeRecordsDao 查询与聚合（SQL）', () {
    final base = DateTime(2026, 12, 1, 10);
    DateTime at(int minute) => base.add(Duration(minutes: minute));

    /// 主夹具：覆盖 5 台主机、安装/服务/文件/权限/其他类型、各种回滚态、
    /// 旧行 rolledBack=1 兼容镜像、本机还原对、同毫秒并列时间戳。
    Future<void> seedMain() async {
      await ChangeRecordsDao.upsert(ChangeRecord(
        id: 'p1',
        hostId: 'web-01',
        command: 'sudo apt install nginx',
        type: ChangeType.install,
        rollbackCommand: 'sudo apt remove nginx',
        timestamp: at(1),
        success: true,
      ));
      await ChangeRecordsDao.upsert(ChangeRecord(
        id: 'p2',
        hostId: 'web-01',
        command: 'systemctl start app',
        type: ChangeType.startService,
        rollbackCommand: 'systemctl stop app',
        rollbackStatus: ChangeRollbackStatus.success,
        timestamp: at(2),
        success: true,
      ));
      await ChangeRecordsDao.upsert(ChangeRecord(
        id: 'p3',
        hostId: 'db-01',
        command: 'file_patch /etc/my.cnf',
        type: ChangeType.fileOperation,
        source: 'file_patch',
        targets: ['/etc/my.cnf', '/etc/my.extra'],
        rollbackCommand: 'cp /var/backups/my.cnf /etc/my.cnf',
        rollbackStatus: ChangeRollbackStatus.failed,
        rollbackError: 'disk full',
        timestamp: at(3),
        success: true,
      ));
      await ChangeRecordsDao.upsert(ChangeRecord(
        id: 'p4',
        hostId: 'db-01',
        command: 'rm -f /tmp/cache.dat',
        type: ChangeType.fileOperation,
        targets: ['/tmp/cache.dat'],
        rollbackCommand: 'cp /var/backups/cache.dat /tmp/cache.dat',
        rollbackStatus: ChangeRollbackStatus.notProcessed,
        timestamp: at(4),
        success: true,
      ));
      await ChangeRecordsDao.upsert(ChangeRecord(
        id: 'p5',
        hostId: 'web-02',
        command: 'chmod 600 /etc/secret.conf',
        type: ChangeType.permission,
        rollbackStatus: ChangeRollbackStatus.skippedIrreversible,
        timestamp: at(5),
        success: true,
      ));
      await ChangeRecordsDao.upsert(ChangeRecord(
        id: 'p6',
        hostId: 'web-01',
        command: 'yum install Redis',
        type: ChangeType.install,
        rollbackCommand: 'yum remove Redis',
        timestamp: at(6),
        success: true,
      ));
      // 旧行：只有 rolledBack=1 镜像、没有 rollbackStatus（等价已回滚成功）
      await insertRow({
        'id': 'p7',
        'hostId': 'web-03',
        'command': 'rm -f /tmp/legacy',
        'type': 'fileOperation',
        'rollbackCommand': 'rm -f /tmp/legacy',
        'timestamp': at(7).millisecondsSinceEpoch,
        'rolledBack': 1,
      });
      // 本机还原对也算"有回滚方式"
      await ChangeRecordsDao.upsert(ChangeRecord(
        id: 'p8',
        hostId: 'web-02',
        command: 'local_file_delete /home/u/a',
        type: ChangeType.fileOperation,
        localRestoreFrom: '/home/u/a.bak',
        localRestoreTo: '/home/u/a',
        timestamp: at(8),
        success: true,
      ));
      // 同毫秒两条：排序用 id DESC 兜底，保证稳定序
      for (final id in ['tie-a', 'tie-b']) {
        await ChangeRecordsDao.upsert(ChangeRecord(
          id: id,
          hostId: 'tie-host',
          command: 'echo $id > /tmp/$id',
          type: ChangeType.other,
          timestamp: at(9),
          success: true,
        ));
      }
    }

    List<String> idsOf(List<ChangeRecord> list) =>
        list.map((r) => r.id).toList();

    HostChangeSummary summaryOf(
            List<HostChangeSummary> list, String hostId) =>
        list.singleWhere((s) => s.hostId == hostId);

    test('queryPage：无条件下按时间倒序、同毫秒按 id 倒序，total 准确', () async {
      await seedMain();
      final page = await ChangeRecordsDao.queryPage();
      expect(idsOf(page.records),
          ['tie-b', 'tie-a', 'p8', 'p7', 'p6', 'p5', 'p4', 'p3', 'p2', 'p1']);
      expect(page.total, 10);
    });

    test('queryPage：hostId / type 等值过滤，未知值返回空页但 total 为 0', () async {
      await seedMain();
      final web01 = await ChangeRecordsDao.queryPage(hostId: 'web-01');
      expect(idsOf(web01.records), ['p6', 'p2', 'p1']);
      expect(web01.total, 3);

      final install = await ChangeRecordsDao.queryPage(type: ChangeType.install);
      expect(idsOf(install.records), ['p6', 'p1']);
      expect(install.total, 2);

      final fileOp =
          await ChangeRecordsDao.queryPage(type: ChangeType.fileOperation);
      expect(idsOf(fileOp.records), ['p8', 'p7', 'p4', 'p3']);
      expect(fileOp.total, 4);

      final ghost = await ChangeRecordsDao.queryPage(hostId: 'ghost-host');
      expect(ghost.records, isEmpty);
      expect(ghost.total, 0);

      final noType = await ChangeRecordsDao.queryPage(type: ChangeType.uninstall);
      expect(noType.records, isEmpty);
      expect(noType.total, 0);
    });

    test('queryPage：onlyRollbackable 排除已成功（含旧行 rolledBack=1 镜像）与不可回滚的',
        () async {
      await seedMain();
      // p2 已 success、p7 旧行 rolledBack=1 等价 success → 排除；
      // p5 无回滚命令也无本机还原对 → 排除；
      // p1/null、p3/failed、p4/notProcessed、p6/null、p8(本机还原对) → 保留
      final page =
          await ChangeRecordsDao.queryPage(onlyRollbackable: true);
      expect(idsOf(page.records), ['p8', 'p6', 'p4', 'p3', 'p1']);
      expect(page.total, 5);

      final web01 = await ChangeRecordsDao.queryPage(
          hostId: 'web-01', onlyRollbackable: true);
      expect(idsOf(web01.records), ['p6', 'p1']);
      expect(web01.total, 2);
    });

    test('queryPage：onlyRollbackFailed 只保留 failed，且不受 rolledBack 旧镜像影响',
        () async {
      await seedMain();
      final failed =
          await ChangeRecordsDao.queryPage(onlyRollbackFailed: true);
      expect(idsOf(failed.records), ['p3']);
      expect(failed.total, 1);

      final web01 = await ChangeRecordsDao.queryPage(
          hostId: 'web-01', onlyRollbackFailed: true);
      expect(web01.records, isEmpty);
      expect(web01.total, 0);

      final db01 = await ChangeRecordsDao.queryPage(
          hostId: 'db-01', onlyRollbackFailed: true);
      expect(idsOf(db01.records), ['p3']);
    });

    test('queryPage：keyword 命中 command / targets / hostId，ASCII 大小写不敏感，空白忽略',
        () async {
      await seedMain();
      final redis = await ChangeRecordsDao.queryPage(keyword: 'REDIS');
      expect(idsOf(redis.records), ['p6'],
          reason: '命中 command，且大小写不敏感');
      expect(redis.total, 1);

      final target = await ChangeRecordsDao.queryPage(keyword: 'MY.EXTRA');
      expect(idsOf(target.records), ['p3'], reason: '命中 targets JSON 文本');

      final host = await ChangeRecordsDao.queryPage(keyword: 'DB-01');
      expect(idsOf(host.records), ['p4', 'p3'], reason: '命中 hostId');
      expect(host.total, 2);

      final blank = await ChangeRecordsDao.queryPage(keyword: '   ');
      expect(blank.records, hasLength(10), reason: '空白关键字等于不过滤');
      expect(blank.total, 10);

      final miss = await ChangeRecordsDao.queryPage(keyword: 'no-such-text');
      expect(miss.records, isEmpty);
      expect(miss.total, 0);
    });

    test('queryPage：keywordHostIds / keywordTypes 与关键字各维度是 OR 关系，仅在有关键字时生效',
        () async {
      await seedMain();
      // 纯维度命中（关键字本身匹配不到任何列）
      final byHost = await ChangeRecordsDao.queryPage(
        keyword: 'no-such-text',
        keywordHostIds: const {'web-02'},
      );
      expect(idsOf(byHost.records), ['p8', 'p5']);
      expect(byHost.total, 2);

      final byType = await ChangeRecordsDao.queryPage(
        keyword: 'no-such-text',
        keywordTypes: const {ChangeType.permission},
      );
      expect(idsOf(byType.records), ['p5']);
      expect(byType.total, 1);

      // 关键字命中一条 + 类型命中另一条 → OR 合并
      final union = await ChangeRecordsDao.queryPage(
        keyword: 'yum',
        keywordTypes: const {ChangeType.permission},
      );
      expect(idsOf(union.records), ['p6', 'p5']);
      expect(union.total, 2);

      // 无关键字时维度集合不参与过滤（服务层也只在关键字非空时换算）
      final noKeyword = await ChangeRecordsDao.queryPage(
        keyword: '',
        keywordHostIds: const {'db-01'},
      );
      expect(noKeyword.total, 10,
          reason: '空白关键字不能因维度集合而误过滤整张表');
    });

    test('queryPage：keyword 里的 % _ \\ 按字面量匹配（LIKE 通配符已转义）', () async {
      final ts = at(1);
      Future<void> put(String id, String command) => ChangeRecordsDao.upsert(
            ChangeRecord(
              id: id,
              hostId: 'esc-host',
              command: command,
              type: ChangeType.other,
              timestamp: ts,
              success: true,
            ),
          );
      await put('esc-pct', 'echo 100% > /tmp/a');
      await put('esc-100x', 'echo 100x > /tmp/a'); // 若 % 未转义会误命中
      await put('esc-us', 'echo foo_bar > /tmp/b');
      await put('esc-plain', 'echo fooxbar > /tmp/d'); // 若 _ 未转义会误命中
      await put('esc-bs', r'echo a\b > /tmp/c');
      await put('esc-ab', 'echo ab > /tmp/f'); // 若 \ 未转义会误命中

      Future<List<String>> search(String kw) async =>
          idsOf((await ChangeRecordsDao.queryPage(keyword: kw)).records);

      expect(await search('100%'), ['esc-pct'],
          reason: '% 必须按字面量匹配，不能匹配 100x');
      expect(await search('%'), ['esc-pct'],
          reason: '单独的 % 不能当成"匹配所有行"');
      expect(await search('foo_bar'), ['esc-us'],
          reason: '_ 必须按字面量匹配，不能匹配任意单字符');
      expect(await search('_'), ['esc-us']);
      expect(await search(r'a\b'), ['esc-bs'],
          reason: '反斜杠转义后不能退化成 ESCAPE 前缀');
    });

    test('queryPage：limit / offset / total 分页与边界', () async {
      await seedMain();
      const allOrder = [
        'tie-b', 'tie-a', 'p8', 'p7', 'p6', 'p5', 'p4', 'p3', 'p2', 'p1'
      ];

      final first = await ChangeRecordsDao.queryPage(limit: 3);
      expect(idsOf(first.records), allOrder.sublist(0, 3));
      expect(first.total, 10, reason: 'total 是满足条件的总数，与当前页无关');

      final second = await ChangeRecordsDao.queryPage(limit: 3, offset: 3);
      expect(idsOf(second.records), allOrder.sublist(3, 6));
      expect(second.total, 10);

      final tail = await ChangeRecordsDao.queryPage(limit: 5, offset: 8);
      expect(idsOf(tail.records), allOrder.sublist(8, 10),
          reason: '最后一页不足 limit 时按实际条数返回');
      expect(tail.total, 10);

      // offset 等于 / 超过 total：空 records 但 total 仍正确
      for (final offset in [10, 99]) {
        final beyond =
            await ChangeRecordsDao.queryPage(limit: 5, offset: offset);
        expect(beyond.records, isEmpty, reason: 'offset=$offset');
        expect(beyond.total, 10, reason: 'offset=$offset');
      }

      // limit <= 0 只数数
      for (final limit in [0, -1]) {
        final none = await ChangeRecordsDao.queryPage(limit: limit);
        expect(none.records, isEmpty, reason: 'limit=$limit');
        expect(none.total, 10, reason: 'limit=$limit');
      }

      final noMatch =
          await ChangeRecordsDao.queryPage(keyword: 'nothing', limit: 0);
      expect(noMatch.records, isEmpty);
      expect(noMatch.total, 0);

      // 负 offset 夹到 0，不抛 sqflite 参数错误
      final negative = await ChangeRecordsDao.queryPage(limit: 2, offset: -1);
      expect(idsOf(negative.records), allOrder.sublist(0, 2));
      expect(negative.total, 10);

      // 过滤后分页：total 是过滤后的总数
      final filtered =
          await ChangeRecordsDao.queryPage(keyword: 'db-01', limit: 1);
      expect(idsOf(filtered.records), ['p4']);
      expect(filtered.total, 2);
      final filtered2 = await ChangeRecordsDao.queryPage(
          keyword: 'db-01', limit: 1, offset: 1);
      expect(idsOf(filtered2.records), ['p3']);
      expect(filtered2.total, 2);
    });

    test('hostSummaries：按主机分组计数、最近时间、失败数与可回滚数，按最近时间倒序',
        () async {
      await seedMain();
      final summaries = await ChangeRecordsDao.hostSummaries();
      expect(summaries.map((s) => s.hostId).toList(),
          ['tie-host', 'web-02', 'web-03', 'web-01', 'db-01'],
          reason: '按 lastTimestamp DESC；web-03 的旧行 rolledBack=1 不计入可回滚');

      final tie = summaryOf(summaries, 'tie-host');
      expect(tie.total, 2);
      expect(tie.lastTimestamp, at(9));
      expect(tie.rollbackFailed, 0);
      expect(tie.rollbackable, 0);

      final web02 = summaryOf(summaries, 'web-02');
      expect(web02.total, 2);
      expect(web02.lastTimestamp, at(8));
      expect(web02.rollbackFailed, 0);
      expect(web02.rollbackable, 1, reason: '只有 p8 本机还原对可回滚');

      final web03 = summaryOf(summaries, 'web-03');
      expect(web03.total, 1);
      expect(web03.lastTimestamp, at(7));
      expect(web03.rollbackFailed, 0);
      expect(web03.rollbackable, 0,
          reason: '旧行 rolledBack=1 等价已回滚成功，不算可回滚');

      final web01 = summaryOf(summaries, 'web-01');
      expect(web01.total, 3);
      expect(web01.lastTimestamp, at(6));
      expect(web01.rollbackFailed, 0);
      expect(web01.rollbackable, 2, reason: 'p1/p6 可回滚，p2 已 success 排除');

      final db01 = summaryOf(summaries, 'db-01');
      expect(db01.total, 2);
      expect(db01.lastTimestamp, at(4));
      expect(db01.rollbackFailed, 1, reason: 'p3 failed');
      expect(db01.rollbackable, 2,
          reason: 'failed 与 notProcessed 都还没撤销成功，仍可重试');
    });

    test('hostSummaries：最近时间相同的多台主机按 hostId 升序（排序稳定）', () async {
      final ts = DateTime(2026, 12, 2, 8);
      for (final host in ['b-host', 'a-host', 'c-host']) {
        await ChangeRecordsDao.upsert(ChangeRecord(
          id: 'tie-$host',
          hostId: host,
          command: 'echo x > /tmp/x',
          type: ChangeType.other,
          timestamp: ts,
          success: true,
        ));
      }
      final summaries = await ChangeRecordsDao.hostSummaries();
      expect(summaries.map((s) => s.hostId).toList(),
          ['a-host', 'b-host', 'c-host']);
    });

    test('hostSummaries：筛选透传与 queryPage 同口径，只在命中的主机上聚合', () async {
      await seedMain();

      // 只看安装类 → 只有 web-01（p1/p6；p6 最近）
      final install = await ChangeRecordsDao.hostSummaries(
          type: ChangeType.install);
      expect(install.map((s) => s.hostId).toList(), ['web-01']);
      expect(install.single.total, 2);
      expect(install.single.lastTimestamp, at(6));
      expect(install.single.rollbackable, 2);

      // 只看可回滚 → 与 queryPage(onlyRollbackable) 的 5 条一一对应
      final rollbackable =
          await ChangeRecordsDao.hostSummaries(onlyRollbackable: true);
      expect(rollbackable.map((s) => s.hostId).toList(),
          ['web-02', 'web-01', 'db-01']);
      expect(rollbackable.map((s) => s.total).toList(), [1, 2, 2]);
      expect(summaryOf(rollbackable, 'web-02').rollbackable, 1);
      expect(summaryOf(rollbackable, 'web-01').rollbackable, 2);
      expect(summaryOf(rollbackable, 'db-01').rollbackFailed, 1);
      expect(summaryOf(rollbackable, 'db-01').rollbackable, 2);

      // 只看失败 → 只有 db-01 的 p3
      final failedOnly =
          await ChangeRecordsDao.hostSummaries(onlyRollbackFailed: true);
      expect(failedOnly.map((s) => s.hostId).toList(), ['db-01']);
      expect(failedOnly.single.total, 1);
      expect(failedOnly.single.lastTimestamp, at(3));
      expect(failedOnly.single.rollbackFailed, 1);
      expect(failedOnly.single.rollbackable, 1,
          reason: 'failed 记录尚未撤销成功，计入 rollbackable');

      // keyword 命中 hostId
      final byKeyword = await ChangeRecordsDao.hostSummaries(keyword: 'db-01');
      expect(byKeyword.map((s) => s.hostId).toList(), ['db-01']);
      expect(byKeyword.single.total, 2);
      expect(byKeyword.single.lastTimestamp, at(4));
      expect(byKeyword.single.rollbackFailed, 1);
      expect(byKeyword.single.rollbackable, 2);

      // keywordHostIds：关键字本身匹配不到，由服务层换算的主机维度命中
      final byHostIds = await ChangeRecordsDao.hostSummaries(
        keyword: 'no-such-text',
        keywordHostIds: const {'web-02'},
      );
      expect(byHostIds.map((s) => s.hostId).toList(), ['web-02']);
      expect(byHostIds.single.total, 2);
      expect(byHostIds.single.lastTimestamp, at(8));
      expect(byHostIds.single.rollbackable, 1);

      // keywordTypes：只命中 p5（permission），最近时间随之落到 at(5)
      final byTypes = await ChangeRecordsDao.hostSummaries(
        keyword: 'no-such-text',
        keywordTypes: const {ChangeType.permission},
      );
      expect(byTypes.map((s) => s.hostId).toList(), ['web-02']);
      expect(byTypes.single.total, 1);
      expect(byTypes.single.lastTimestamp, at(5));
      expect(byTypes.single.rollbackable, 0);

      // 关键字 + 类型 OR → web-01(p6) 与 web-02(p5)，按最近时间倒序
      final union = await ChangeRecordsDao.hostSummaries(
        keyword: 'yum',
        keywordTypes: const {ChangeType.permission},
      );
      expect(union.map((s) => s.hostId).toList(), ['web-01', 'web-02']);
      expect(union.map((s) => s.total).toList(), [1, 1]);
      expect(summaryOf(union, 'web-01').lastTimestamp, at(6));
      expect(summaryOf(union, 'web-02').lastTimestamp, at(5));

      // 多条件交集：type + keyword
      final narrow = await ChangeRecordsDao.hostSummaries(
          type: ChangeType.fileOperation, keyword: 'my.cnf');
      expect(narrow.map((s) => s.hostId).toList(), ['db-01']);
      expect(narrow.single.total, 1);
      expect(narrow.single.lastTimestamp, at(3));
    });

    test('hostSummaries：空库返回空列表', () async {
      expect(await ChangeRecordsDao.hostSummaries(), isEmpty);
    });

    test('getByConversationIds：按会话分组，组内按执行顺序（时间升序、同毫秒 id 升序），跨主机同属一任务',
        () async {
      await ChangeRecordsDao.upsert(ChangeRecord(
        id: 'c-a2',
        hostId: 'web-01',
        command: 'echo a2 > /tmp/a2',
        type: ChangeType.other,
        conversationId: 'convA',
        timestamp: base.add(const Duration(minutes: 1)),
        success: true,
      ));
      await ChangeRecordsDao.upsert(ChangeRecord(
        id: 'c-a1',
        hostId: 'db-01',
        command: 'echo a1 > /tmp/a1',
        type: ChangeType.other,
        conversationId: 'convA',
        timestamp: base.add(const Duration(minutes: 1)),
        success: true,
      ));
      await ChangeRecordsDao.upsert(ChangeRecord(
        id: 'c-a3',
        hostId: 'web-01',
        command: 'echo a3 > /tmp/a3',
        type: ChangeType.other,
        conversationId: 'convA',
        timestamp: base.add(const Duration(minutes: 2)),
        success: true,
      ));
      await ChangeRecordsDao.upsert(ChangeRecord(
        id: 'c-b1',
        hostId: 'web-02',
        command: 'echo b1 > /tmp/b1',
        type: ChangeType.other,
        conversationId: 'convB',
        timestamp: base,
        success: true,
      ));
      await ChangeRecordsDao.upsert(ChangeRecord(
        id: 'c-none',
        hostId: 'web-01',
        command: 'echo none > /tmp/none',
        type: ChangeType.other,
        timestamp: base.add(const Duration(minutes: 1)),
        success: true,
      ));
      await insertRow({
        'id': 'c-empty',
        'conversationId': '',
        'timestamp': base.add(const Duration(minutes: 3)).millisecondsSinceEpoch,
      });

      final map =
          await ChangeRecordsDao.getByConversationIds(['convA', 'convB']);
      expect(map.keys.toSet(), {'convA', 'convB'},
          reason: '空会话 id 的记录不能落进空字符串分组');
      expect(idsOf(map['convA']!), ['c-a1', 'c-a2', 'c-a3'],
          reason: '时间升序；同毫秒按 id 升序；跨主机仍属同一任务');
      expect(map['convA']!.map((r) => r.hostId).toSet(), {'db-01', 'web-01'});
      expect(idsOf(map['convB']!), ['c-b1']);

      // 重复 id 去重
      final dup = await ChangeRecordsDao.getByConversationIds(
          ['convA', 'convA']);
      expect(idsOf(dup['convA']!), ['c-a1', 'c-a2', 'c-a3']);
    });

    test('getByConversationIds：忽略空 / 空白 id，未知会话不产生空组', () async {
      await ChangeRecordsDao.upsert(ChangeRecord(
        id: 'only-a',
        hostId: 'web-01',
        command: 'echo a > /tmp/a',
        type: ChangeType.other,
        conversationId: 'convA',
        timestamp: base,
        success: true,
      ));
      await insertRow({
        'id': 'empty-conv',
        'conversationId': '',
        'timestamp': base.millisecondsSinceEpoch,
      });
      // 纯空白会话 id 的行：正常写入路径不会产生，但即便库里手工存在，
      // 传入空白 id 也必须被忽略而不是把它当成一个任务分组查出
      await insertRow({
        'id': 'blank-conv',
        'conversationId': '   ',
        'timestamp': base.millisecondsSinceEpoch,
      });

      expect(await ChangeRecordsDao.getByConversationIds([]), isEmpty);
      expect(await ChangeRecordsDao.getByConversationIds(['', '']), isEmpty,
          reason: '空 id 被忽略，不查询也不产生空分组');
      expect(
          await ChangeRecordsDao.getByConversationIds(['', '   ']), isEmpty,
          reason: '空白 id 被 trim 后忽略；即使库里有空/空白会话行也不会被带出');
      expect(await ChangeRecordsDao.getByConversationIds(['ghost']), isEmpty,
          reason: '查不到记录时不返回 ghost: [] 空组');
    });

    test('getByConversationIds：超过 500 个会话 id 分块查询，首尾分组完整', () async {
      const n = 620; // > 分块大小 500，覆盖多块拼接
      final batch = db.batch();
      for (var i = 0; i < n; i++) {
        batch.insert('change_records', {
          'id': 'conv-chunk-$i',
          'hostId': 'web-01',
          'command': 'echo $i',
          'type': 'other',
          'conversationId': 'conv-$i',
          'timestamp': base.millisecondsSinceEpoch + i,
          'success': 1,
          'rolledBack': 0,
        });
      }
      await batch.commit(noResult: true);

      final map = await ChangeRecordsDao.getByConversationIds(
          [for (var i = 0; i < n; i++) 'conv-$i']);

      expect(map, hasLength(n));
      expect(map['conv-0']!.single.id, 'conv-chunk-0');
      expect(map['conv-499']!.single.id, 'conv-chunk-499');
      expect(map['conv-500']!.single.id, 'conv-chunk-500');
      expect(map['conv-619']!.single.id, 'conv-chunk-619');
    });

    test('getLocalRestorePaths：去重、忽略 null 与空串', () async {
      await ChangeRecordsDao.upsert(ChangeRecord(
        id: 'l1',
        hostId: 'local',
        command: 'local_file_delete /home/u/a',
        type: ChangeType.fileOperation,
        localRestoreFrom: '/home/u/a.bak',
        localRestoreTo: '/home/u/a',
        timestamp: base,
        success: true,
      ));
      await ChangeRecordsDao.upsert(ChangeRecord(
        id: 'l2',
        hostId: 'local',
        command: 'local_file_delete /home/u/a',
        type: ChangeType.fileOperation,
        localRestoreFrom: '/home/u/a.bak',
        localRestoreTo: '/home/u/a',
        timestamp: at(1),
        success: true,
      ));
      await ChangeRecordsDao.upsert(ChangeRecord(
        id: 'l3',
        hostId: 'local',
        command: 'local_file_delete /home/u/b',
        type: ChangeType.fileOperation,
        localRestoreFrom: '/home/u/b.bak',
        localRestoreTo: '/home/u/b',
        timestamp: at(2),
        success: true,
      ));
      await ChangeRecordsDao.upsert(ChangeRecord(
        id: 'l4',
        hostId: 'web-01',
        command: 'rm -f /tmp/x',
        type: ChangeType.fileOperation,
        timestamp: at(3),
        success: true,
      ));
      await ChangeRecordsDao.upsert(ChangeRecord(
        id: 'l5',
        hostId: 'local',
        command: 'local_file_delete /home/u/empty',
        type: ChangeType.fileOperation,
        localRestoreFrom: '',
        localRestoreTo: '',
        timestamp: at(4),
        success: true,
      ));

      final paths = await ChangeRecordsDao.getLocalRestorePaths();
      expect(paths, hasLength(2));
      expect(paths.toSet(), {'/home/u/a.bak', '/home/u/b.bak'});
    });

    test('getById / getByHost：主键单条、未知返回 null；按主机过滤 + 倒序 + limit',
        () async {
      expect(await ChangeRecordsDao.getById('ghost'), isNull);

      for (final e in {
        'h1-old': ('h1', 0),
        'h1-mid': ('h1', 1),
        'h1-new': ('h1', 2),
        'h2-only': ('h2', 3),
      }.entries) {
        await ChangeRecordsDao.upsert(ChangeRecord(
          id: e.key,
          hostId: e.value.$1,
          command: 'echo ${e.key} > /tmp/${e.key}',
          type: ChangeType.other,
          timestamp: at(e.value.$2),
          success: true,
        ));
      }

      final one = await ChangeRecordsDao.getById('h1-mid');
      expect(one, isNotNull);
      expect(one!.hostId, 'h1');
      expect(one.command, 'echo h1-mid > /tmp/h1-mid');

      final h1 = await ChangeRecordsDao.getByHost('h1');
      expect(idsOf(h1), ['h1-new', 'h1-mid', 'h1-old']);

      final limited = await ChangeRecordsDao.getByHost('h1', limit: 2);
      expect(idsOf(limited), ['h1-new', 'h1-mid']);

      expect(await ChangeRecordsDao.getByHost('ghost-host'), isEmpty);
    });
  });
}
