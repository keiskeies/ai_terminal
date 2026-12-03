import 'dart:io';

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:ai_terminal/core/db_init.dart';
import 'package:ai_terminal/models/task_checkpoint.dart';
import 'package:ai_terminal/models/task_rollback_report.dart';
import 'package:ai_terminal/services/checkpoint_service.dart';
import 'package:ai_terminal/services/command_executor.dart';
import 'package:ai_terminal/services/daos.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _checkpointTable = '''
  CREATE TABLE task_checkpoints (
    id TEXT PRIMARY KEY,
    taskId TEXT NOT NULL,
    hostId TEXT NOT NULL,
    status TEXT NOT NULL,
    sizeBytes INTEGER NOT NULL DEFAULT 0,
    createdAt INTEGER NOT NULL,
    finalizedAt INTEGER,
    expiresAt INTEGER
  )
''';

const _entryTable = '''
  CREATE TABLE checkpoint_entries (
    id TEXT PRIMARY KEY,
    checkpointId TEXT NOT NULL,
    kind TEXT NOT NULL,
    target TEXT NOT NULL,
    backupPath TEXT,
    beforeJson TEXT,
    rollbackCommand TEXT,
    sequence INTEGER NOT NULL,
    createdAt INTEGER NOT NULL
  )
''';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Database db;
  late Directory tempRoot;
  late CheckpointService service;

  setUp(() async {
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath,
        options: OpenDatabaseOptions(singleInstance: false));
    await db.execute(_checkpointTable);
    await db.execute(_entryTable);
    TaskCheckpointsDao.databaseOverride = db;
    await TaskCheckpointsDao.loadCache();

    tempRoot = await Directory.systemTemp.createTemp('ckpt_test_');
    service = CheckpointService(
      supportDirProvider: () async => tempRoot,
      maxFileBytes: 1024,
      maxTaskBytes: 4096,
      retentionDays: 7,
    );
  });

  tearDown(() async {
    TaskCheckpointsDao.databaseOverride = null;
    await db.close();
    if (tempRoot.existsSync()) {
      tempRoot.deleteSync(recursive: true);
    }
  });

  test('checkpoint 与 entry 的 JSON 往返保持字段', () {
    final cp = TaskCheckpoint(
      id: 'cp1',
      taskId: 't1',
      hostId: 'local',
      status: CheckpointStatus.committed,
      sizeBytes: 12,
      createdAt: DateTime.utc(2026, 12, 4),
      expiresAt: DateTime.utc(2026, 12, 11),
    );
    final restored = TaskCheckpoint.fromJson(cp.toJson());
    expect(restored.id, cp.id);
    expect(restored.status, CheckpointStatus.committed);
    expect(restored.expiresAt, cp.expiresAt);

    final entry = CheckpointEntry(
      id: 'e1',
      checkpointId: 'cp1',
      kind: CheckpointEntryKind.file,
      target: '/etc/nginx/nginx.conf',
      backupPath: '/tmp/x',
      before: const {'exists': true, 'mode': '644'},
      sequence: 2,
      createdAt: DateTime.utc(2026, 12, 4),
      sizeBytes: 12,
    );
    final e2 = CheckpointEntry.fromJson(entry.toJson());
    expect(e2.kind, CheckpointEntryKind.file);
    expect(e2.before['mode'], '644');
    expect(e2.sequence, 2);
  });

  test('本机文件采集与逆序回滚恢复到任务前内容', () async {
    final file = File('${tempRoot.path}/app.conf');
    file.writeAsStringSync('original');

    final entry = await service.captureFile(
      taskId: 'task-1',
      hostId: 'local',
      path: file.path,
      executor: null,
      isLocal: true,
    );
    expect(entry, isNotNull);
    expect(entry!.backupPath, isNotNull);
    expect(File(entry.backupPath!).existsSync(), isTrue);
    expect(entry.before['sha256'], isNotNull);

    file.writeAsStringSync('changed');
    final report = await service.rollback('task-1',
        executor: null, isLocal: true);

    expect(report.items.length, 1);
    expect(report.fullyRestored, isTrue);
    expect(file.readAsStringSync(), 'original');
    expect(report.successCount, 1);
    expect(report.failureCount, 0);

    final cp = await TaskCheckpointsDao.getByTaskId('task-1');
    expect(cp?.status, CheckpointStatus.rolledBack);
  });

  test('同一文件多次采集按逆序恢复，最终回到最早状态', () async {
    final file = File('${tempRoot.path}/multi.conf');
    file.writeAsStringSync('v1');

    await service.captureFile(
        taskId: 'task-2',
        hostId: 'local',
        path: file.path,
        executor: null,
        isLocal: true);
    file.writeAsStringSync('v2');
    await service.captureFile(
        taskId: 'task-2',
        hostId: 'local',
        path: file.path,
        executor: null,
        isLocal: true);
    file.writeAsStringSync('v3');

    final entries = await TaskCheckpointsDao.getEntries(
        (await TaskCheckpointsDao.getByTaskId('task-2'))!.id);
    expect(entries.length, 2);
    expect(entries[0].sequence, lessThan(entries[1].sequence));

    final report =
        await service.rollback('task-2', executor: null, isLocal: true);
    expect(report.fullyRestored, isTrue);
    expect(file.readAsStringSync(), 'v1');
  });

  test('任务期间新建的文件在回滚时删除', () async {
    final path = '${tempRoot.path}/new.conf';
    await service.captureFile(
        taskId: 'task-3',
        hostId: 'local',
        path: path,
        executor: null,
        isLocal: true);
    final file = File(path)..writeAsStringSync('created');
    expect(file.existsSync(), isTrue);

    final report =
        await service.rollback('task-3', executor: null, isLocal: true);
    expect(report.fullyRestored, isTrue);
    expect(file.existsSync(), isFalse);
  });

  test('超过单文件上限时降级为不可恢复并如实报告跳过', () async {
    final file = File('${tempRoot.path}/big.conf')
      ..writeAsBytesSync(List<int>.filled(2048, 65));

    final entry = await service.captureFile(
        taskId: 'task-4',
        hostId: 'local',
        path: file.path,
        executor: null,
        isLocal: true);
    expect(entry, isNotNull);
    expect(entry!.backupPath, isNull);
    expect(entry.before['note'].toString(), contains('超过'));

    file.writeAsStringSync('after');
    final report =
        await service.rollback('task-4', executor: null, isLocal: true);
    expect(report.fullyRestored, isFalse);
    expect(report.skippedCount, 1);
    // 没有备份的项不能被报告成“已恢复”
    expect(file.readAsStringSync(), 'after');
  });

  test('目录目标不自动备份并在报告中标记跳过', () async {
    final dir = Directory('${tempRoot.path}/conf.d')..createSync();
    final entry = await service.captureFile(
        taskId: 'task-5',
        hostId: 'local',
        path: dir.path,
        executor: null,
        isLocal: true);
    expect(entry!.backupPath, isNull);
    expect(entry.before['note'].toString(), contains('目录'));

    final report =
        await service.rollback('task-5', executor: null, isLocal: true);
    expect(report.skippedCount, 1);
    expect(report.fullyRestored, isFalse);
  });

  test('finalize 将 open 收口为 committed 并设置过期时间', () async {
    await service.captureFile(
        taskId: 'task-6',
        hostId: 'local',
        path: '${tempRoot.path}/f.conf',
        executor: null,
        isLocal: true);
    await service.finalize('task-6', hostId: 'local');
    final cp = await TaskCheckpointsDao.getByTaskId('task-6');
    expect(cp?.status, CheckpointStatus.committed);
    expect(cp?.finalizedAt, isNotNull);
    expect(cp?.expiresAt, isNotNull);
  });

  test('v13 升 v14 创建运维表并给 change_records 加关联列', () async {
    final legacy = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath,
        options: OpenDatabaseOptions(singleInstance: false));
    addTearDown(legacy.close);
    await legacy.execute('''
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
        rolledBack INTEGER NOT NULL DEFAULT 0
      )
    ''');

    await DbInit.migrateSchemaForTesting(legacy, 13, 14);

    final tables = await legacy.rawQuery(
        "SELECT name FROM sqlite_master WHERE type = 'table'");
    final names = tables.map((r) => r['name'] as String).toSet();
    expect(names, contains('change_plans'));
    expect(names, contains('task_checkpoints'));
    expect(names, contains('checkpoint_entries'));
    expect(names, contains('host_profiles'));
    expect(names, contains('managed_jobs'));
    expect(names, contains('runbook_schedules'));
    expect(names, contains('runbook_runs'));

    final columns = await legacy.rawQuery('PRAGMA table_info(change_records)');
    final colNames = columns.map((r) => r['name'] as String).toSet();
    expect(colNames, containsAll(['taskId', 'checkpointId', 'planId']));
  });

  test('回滚报告区分成功/失败/跳过', () {
    final report = TaskRollbackReport(
      checkpointId: 'cp',
      taskId: 't',
      hostId: 'local',
      startedAt: DateTime.utc(2026, 12, 4),
      finishedAt: DateTime.utc(2026, 12, 4),
      items: const [
        RollbackItemResult(
          target: 'a',
          kind: CheckpointEntryKind.file,
          success: true,
          message: 'ok',
        ),
        RollbackItemResult(
          target: 'b',
          kind: CheckpointEntryKind.package,
          success: false,
          skipped: true,
          message: 'manual',
        ),
        RollbackItemResult(
          target: 'c',
          kind: CheckpointEntryKind.command,
          success: false,
          message: 'failed',
        ),
      ],
    );
    expect(report.successCount, 1);
    expect(report.skippedCount, 1);
    expect(report.failureCount, 1);
    expect(report.fullyRestored, isFalse);
    expect(report.hasFailure, isTrue);
  });

  test('POSIX 服务变更采集状态并回滚到原状态', () async {
    final ex = _FakeExecutor((cmd) async {
      if (cmd.contains('systemctl is-active')) return _ok('active\n');
      if (cmd.contains('systemctl is-enabled')) return _ok('enabled\n');
      return _ok('');
    });
    final entry = await service.captureService(
      taskId: 'task-svc',
      hostId: 'h1',
      unit: 'nginx',
      executor: ex,
      isLocal: false,
    );
    expect(entry, isNotNull);
    expect(entry!.kind, CheckpointEntryKind.service);
    expect(entry.before['active'], 'active');
    expect(entry.before['enabled'], 'enabled');
    expect(entry.rollbackCommand, contains('systemctl start nginx'));
    expect(entry.rollbackCommand, contains('systemctl enable nginx'));

    final report =
        await service.rollback('task-svc', executor: ex, isLocal: false);
    expect(report.fullyRestored, isTrue);
    expect(report.successCount, 1);
    expect(
        ex.executedCommands
            .any((c) => c.contains('systemctl start nginx')),
        isTrue);
  });

  test('包变更记录安装前版本；回滚如实标记需人工确认', () async {
    final ex = _FakeExecutor((cmd) async {
      if (cmd.contains('dpkg-query')) return _ok('1.2.3\n');
      return _err();
    });
    final entry = await service.capturePackage(
      taskId: 'task-pkg',
      hostId: 'h1',
      packageName: 'nginx',
      executor: ex,
      isLocal: false,
    );
    expect(entry, isNotNull);
    expect(entry!.kind, CheckpointEntryKind.package);
    expect(entry.before['version'], '1.2.3');
    expect(entry.before['manager'], 'dpkg');
    expect(entry.rollbackCommand, isNull);

    final report =
        await service.rollback('task-pkg', executor: ex, isLocal: false);
    expect(report.fullyRestored, isFalse);
    expect(report.skippedCount, 1);
    expect(report.items.single.message, contains('人工确认'));
    expect(report.items.single.message, contains('1.2.3'));
  });

  test('执行器未连接时服务与包采集降级留痕，回滚标记跳过', () async {
    final ex = _FakeExecutor((cmd) async => _ok(''));
    ex.connected = false;

    final svc = await service.captureService(
      taskId: 'task-off',
      hostId: 'h1',
      unit: 'nginx',
      executor: ex,
      isLocal: false,
    );
    expect(svc!.before['note'].toString(), contains('未连接'));
    expect(svc.rollbackCommand, isNull);

    final pkg = await service.capturePackage(
      taskId: 'task-off',
      hostId: 'h1',
      packageName: 'nginx',
      executor: ex,
      isLocal: false,
    );
    expect(pkg!.before['note'].toString(), contains('未连接'));

    final report =
        await service.rollback('task-off', executor: ex, isLocal: false);
    expect(report.skippedCount, 2);
    expect(report.fullyRestored, isFalse);
  });
}

CommandResult _ok(String stdout) => CommandResult(
    stdout: stdout, stderr: '', exitCode: 0, duration: Duration.zero);

CommandResult _err() => CommandResult(
    stdout: '', stderr: 'not found', exitCode: 1, duration: Duration.zero);

class _FakeExecutor implements CommandExecutor {
  _FakeExecutor(this.handler);

  final Future<CommandResult> Function(String command) handler;
  final List<String> executedCommands = [];
  bool connected = true;

  @override
  bool get isConnected => connected;

  @override
  Stream<String> get output => const Stream.empty();

  @override
  void execute(String command) {
    executedCommands.add(command);
  }

  @override
  void writeToTerminal(String data) {}

  @override
  Future<CommandResult> executeAndWait(
    String command, {
    Duration timeout = const Duration(seconds: 60),
    Completer<void>? cancelToken,
    String? sudoPassword,
    Future<String?> Function(String prompt)? onInteractivePrompt,
  }) async {
    executedCommands.add(command);
    return handler(command);
  }

  @override
  Future<CommandResult> writeFileViaPty({
    required String path,
    required Uint8List content,
    bool useSudo = false,
    Duration timeout = const Duration(seconds: 30),
    Completer<void>? cancelToken,
  }) async {
    return _ok('');
  }

  @override
  Future<String> runOnce(String command,
      {Duration timeout = const Duration(seconds: 5)}) async {
    executedCommands.add(command);
    return (await handler(command)).stdout;
  }
}
