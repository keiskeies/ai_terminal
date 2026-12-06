import 'dart:async';
import 'dart:typed_data';

import 'package:ai_terminal/core/safety_guard.dart';
import 'package:ai_terminal/models/agent_permission_mode.dart';
import 'package:ai_terminal/models/runbook.dart';
import 'package:ai_terminal/models/runbook_schedule.dart';
import 'package:ai_terminal/services/command_executor.dart';
import 'package:ai_terminal/services/change_window_service.dart';
import 'package:ai_terminal/services/daos.dart';
import 'package:ai_terminal/services/runbook_scheduler.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _schedulesTable = '''
  CREATE TABLE runbook_schedules (
    id TEXT PRIMARY KEY,
    runbookId TEXT NOT NULL,
    hostIds TEXT NOT NULL DEFAULT '[]',
    cron TEXT,
    intervalSeconds INTEGER,
    permissionMode TEXT NOT NULL,
    enabled INTEGER NOT NULL DEFAULT 1,
    notify INTEGER NOT NULL DEFAULT 1,
    catchUp INTEGER NOT NULL DEFAULT 1,
    variables TEXT NOT NULL DEFAULT '{}',
    lastRunAt INTEGER,
    nextRunAt INTEGER,
    createdAt INTEGER NOT NULL
  )
''';

const _runsTable = '''
  CREATE TABLE runbook_runs (
    id TEXT PRIMARY KEY,
    scheduleId TEXT NOT NULL,
    runbookId TEXT NOT NULL,
    startedAt INTEGER NOT NULL,
    finishedAt INTEGER,
    success INTEGER NOT NULL DEFAULT 0,
    status TEXT NOT NULL,
    resultSummary TEXT,
    error TEXT,
    notified INTEGER NOT NULL DEFAULT 0
  )
''';

class _FakeExecutor implements CommandExecutor {
  _FakeExecutor({this.exitCode = 0, this.stdout = 'ok'});

  int exitCode;
  String stdout;
  final List<String> commands = [];

  @override
  bool get isConnected => true;

  @override
  Stream<String> get output => const Stream.empty();

  @override
  void execute(String command) {}

  @override
  void writeToTerminal(String data) {}

  @override
  Future<CommandResult> executeAndWait(
    String command, {
    Duration timeout = const Duration(seconds: 60),
    Completer<void>? cancelToken,
    String? sudoPassword,
    Future<String?> Function(String prompt)? onInteractivePrompt,
  }) async =>
      CommandResult(
          stdout: stdout, stderr: '', exitCode: exitCode, duration: Duration.zero);

  @override
  Future<CommandResult> writeFileViaPty({
    required String path,
    required Uint8List content,
    bool useSudo = false,
    Duration timeout = const Duration(seconds: 30),
    Completer<void>? cancelToken,
  }) async =>
      CommandResult(
          stdout: '', stderr: '', exitCode: 0, duration: Duration.zero);

  @override
  Future<String> runOnce(String command,
      {Duration timeout = const Duration(seconds: 5)}) async {
    commands.add(command);
    return '$stdout\n__AI_RUNBOOK_EXIT__:$exitCode';
  }
}

Runbook _runbook({
  String id = 'rb1',
  String content = 'uptime',
  RunbookType type = RunbookType.command,
}) {
  return Runbook.create(
    id: id,
    name: '巡检 $id',
    icon: '🔍',
    type: type,
    category: RunbookCategory.inspection,
    content: content,
  );
}

RunbookSchedule _schedule({
  String id = 'sch1',
  String runbookId = 'rb1',
  required DateTime createdAt,
  DateTime? nextRunAt,
  String? cron,
  int? intervalSeconds,
  bool enabled = true,
  bool catchUp = true,
  bool notify = false,
  AgentPermissionMode mode = AgentPermissionMode.ask,
  List<String> hosts = const ['h1'],
  Map<String, String> variables = const {},
}) {
  return RunbookSchedule(
    id: id,
    runbookId: runbookId,
    hostIds: hosts,
    cron: cron,
    intervalSeconds: intervalSeconds,
    permissionMode: mode,
    enabled: enabled,
    notify: notify,
    catchUp: catchUp,
    variables: variables,
    nextRunAt: nextRunAt,
    createdAt: createdAt,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Database db;
  late DateTime now;
  late _FakeExecutor executor;
  late List<RunbookRunRecord> notified;

  setUp(() async {
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath,
        options: OpenDatabaseOptions(singleInstance: false));
    await db.execute(_schedulesTable);
    await db.execute(_runsTable);
    RunbookSchedulesDao.databaseOverride = db;
    RunbookRunsDao.databaseOverride = db;
    await RunbookSchedulesDao.loadCache();
    now = DateTime(2026, 12, 4, 9, 0);
    executor = _FakeExecutor();
    notified = [];
  });

  tearDown(() async {
    RunbookSchedulesDao.databaseOverride = null;
    RunbookRunsDao.databaseOverride = null;
    await db.close();
  });

  RunbookScheduler scheduler({
    Runbook? runbook,
    bool configured = true,
    AgentStartOutcome agentOutcome = AgentStartOutcome.started,
    bool notifyResult = true,
  }) {
    return RunbookScheduler(
      now: () => now,
      tickInterval: const Duration(days: 1),
      executorResolver: (hostId) => hostId == 'h1' ? executor : null,
      runbookLookup: (id) => runbook ?? _runbook(id: id),
      agentStarter: (rb, s, content) async => agentOutcome,
      notifier: (s, r) async {
        notified.add(r);
        return notifyResult;
      },
    );
  }

  group('频率计算', () {
    test('interval 从 createdAt 对齐，返回严格未来时间', () {
      final createdAt = DateTime(2026, 12, 4, 9, 0);
      final s = _schedule(
          createdAt: createdAt,
          intervalSeconds: 300,
          runbookId: 'rb1');
      expect(RunbookScheduler.computeNextRun(s, DateTime(2026, 12, 4, 9, 3)),
          DateTime(2026, 12, 4, 9, 5));
      expect(RunbookScheduler.computeNextRun(s, DateTime(2026, 12, 4, 9, 5)),
          DateTime(2026, 12, 4, 9, 10));
      expect(
          RunbookScheduler.computeNextRun(s, DateTime(2026, 12, 4, 8, 59)),
          DateTime(2026, 12, 4, 9, 5));
    });

    test('cron */5 与工作日 9 点', () {
      final every5 = _schedule(
        createdAt: DateTime(2026, 12, 4, 9, 0),
        cron: '*/5 * * * *',
      );
      expect(
          RunbookScheduler.computeNextRun(
              every5, DateTime(2026, 12, 4, 9, 2)),
          DateTime(2026, 12, 4, 9, 5));

      final weekday9 = _schedule(
        createdAt: DateTime(2026, 12, 4, 9, 0),
        cron: '0 9 * * 1-5',
      );
      // 2026-12-03 是周四 → 下一次是周五 09:00
      expect(
          RunbookScheduler.computeNextRun(
              weekday9, DateTime(2026, 12, 3, 9, 0)),
          DateTime(2026, 12, 4, 9, 0));
      // 周五 09:00 之后 → 下周一 09:00
      expect(
          RunbookScheduler.computeNextRun(
              weekday9, DateTime(2026, 12, 4, 9, 0)),
          DateTime(2026, 12, 7, 9, 0));
    });

    test('cron 每年 1 月 1 日 0 点', () {
      final yearly = _schedule(
        createdAt: DateTime(2026, 1, 1),
        cron: '0 0 1 1 *',
      );
      expect(
          RunbookScheduler.computeNextRun(yearly, DateTime(2026, 6, 1)),
          DateTime(2027, 1, 1, 0, 0));
    });

    test('cron 校验：段数/范围/步长', () {
      expect(RunbookScheduler.validateCron('* * * * *'), isNull);
      expect(RunbookScheduler.validateCron('*/15 2-6 * * 1,3,5'), isNull);
      expect(RunbookScheduler.validateCron('* * * *'), contains('5 段'));
      expect(RunbookScheduler.validateCron('61 * * * *'), contains('分'));
      expect(RunbookScheduler.validateCron('* * * * */0'), contains('步长'));
      expect(RunbookScheduler.validateCron('* * 32 * *'), contains('日'));
    });
  });

  group('调度触发', () {
    test('到点触发一次：执行命令、写成功记录、推进 nextRun/lastRun', () async {
      final createdAt = now.subtract(const Duration(minutes: 3));
      final s = _schedule(
        createdAt: createdAt,
        intervalSeconds: 60,
        nextRunAt: now.subtract(const Duration(seconds: 30)),
      );
      await RunbookSchedulesDao.upsert(s);

      await scheduler().tick(awaitExecutions: true);

      expect(executor.commands, hasLength(1));
      final runs = await RunbookRunsDao.getBySchedule(s.id);
      expect(runs, hasLength(1));
      expect(runs.single.status, RunbookRunStatus.success);
      expect(runs.single.success, isTrue);

      final stored = await RunbookSchedulesDao.getById(s.id);
      expect(stored!.lastRunAt, now);
      expect(stored.nextRunAt!.isAfter(now), isTrue);
    });

    test('重复 tick 不会重复触发同一时段', () async {
      final s = _schedule(
        createdAt: now.subtract(const Duration(minutes: 3)),
        intervalSeconds: 60,
        nextRunAt: now.subtract(const Duration(seconds: 30)),
      );
      await RunbookSchedulesDao.upsert(s);
      final sc = scheduler();
      await sc.tick(awaitExecutions: true);
      await sc.tick(awaitExecutions: true);

      expect(executor.commands, hasLength(1));
      expect(await RunbookRunsDao.getBySchedule(s.id), hasLength(1));
    });

    test('错过执行 + catchUp=false：跳过并留痕，不执行命令', () async {
      final s = _schedule(
        createdAt: now.subtract(const Duration(hours: 1)),
        intervalSeconds: 60,
        nextRunAt: now.subtract(const Duration(minutes: 10)),
        catchUp: false,
      );
      await RunbookSchedulesDao.upsert(s);

      await scheduler().tick(awaitExecutions: true);

      expect(executor.commands, isEmpty);
      final runs = await RunbookRunsDao.getBySchedule(s.id);
      expect(runs.single.status, RunbookRunStatus.skipped);
      expect(runs.single.resultSummary, contains('错过执行'));
      expect((await RunbookSchedulesDao.getById(s.id))!.nextRunAt!.isAfter(now),
          isTrue);
    });

    test('错过执行 + catchUp=true：补跑一次', () async {
      final s = _schedule(
        createdAt: now.subtract(const Duration(hours: 1)),
        intervalSeconds: 60,
        nextRunAt: now.subtract(const Duration(minutes: 10)),
      );
      await RunbookSchedulesDao.upsert(s);

      await scheduler().tick(awaitExecutions: true);

      expect(executor.commands, hasLength(1));
      final runs = await RunbookRunsDao.getBySchedule(s.id);
      expect(runs.single.status, RunbookRunStatus.success);
    });

    test('禁用后不触发', () async {
      final s = _schedule(
        createdAt: now.subtract(const Duration(minutes: 3)),
        intervalSeconds: 60,
        nextRunAt: now.subtract(const Duration(seconds: 30)),
        enabled: false,
      );
      await RunbookSchedulesDao.upsert(s);

      await scheduler().tick(awaitExecutions: true);

      expect(executor.commands, isEmpty);
      expect(await RunbookRunsDao.getBySchedule(s.id), isEmpty);
    });

    test('写命令默认等待审批，不执行；fullAuto 才执行', () async {
      final createdAt = now.subtract(const Duration(minutes: 3));
      final ask = _schedule(
        id: 'sch-ask',
        createdAt: createdAt,
        intervalSeconds: 60,
        nextRunAt: now.subtract(const Duration(seconds: 30)),
      );
      await RunbookSchedulesDao.upsert(ask);
      await scheduler(runbook: _runbook(content: 'systemctl restart nginx'))
          .tick(awaitExecutions: true);

      expect(executor.commands, isEmpty);
      var runs = await RunbookRunsDao.getBySchedule('sch-ask');
      expect(runs.single.status, RunbookRunStatus.pendingApproval);
      expect(SafetyGuard.check('systemctl restart nginx'), isNot(SafetyLevel.safe));

      now = now.add(const Duration(minutes: 5));
      final auto = _schedule(
        id: 'sch-auto',
        createdAt: now.subtract(const Duration(minutes: 3)),
        intervalSeconds: 60,
        nextRunAt: now.subtract(const Duration(seconds: 30)),
        mode: AgentPermissionMode.fullAuto,
      );
      await RunbookSchedulesDao.upsert(auto);
      await scheduler(runbook: _runbook(content: 'systemctl restart nginx'))
          .tick(awaitExecutions: true);

      expect(executor.commands, hasLength(1));
      runs = await RunbookRunsDao.getBySchedule('sch-auto');
      expect(runs.single.status, RunbookRunStatus.success);
    });

    test('命令非零退出：失败并保留输出证据', () async {
      executor = _FakeExecutor(exitCode: 2, stdout: 'permission denied');
      final s = _schedule(
        createdAt: now.subtract(const Duration(minutes: 3)),
        intervalSeconds: 60,
        nextRunAt: now.subtract(const Duration(seconds: 30)),
      );
      await RunbookSchedulesDao.upsert(s);

      await scheduler().tick(awaitExecutions: true);

      final runs = await RunbookRunsDao.getBySchedule(s.id);
      expect(runs.single.status, RunbookRunStatus.failed);
      expect(runs.single.resultSummary, contains('permission denied'));
      expect(runs.single.error, contains('执行失败'));
    });

    test('未连接主机：失败明确，不静默', () async {      final s = _schedule(
        createdAt: now.subtract(const Duration(minutes: 3)),
        intervalSeconds: 60,
        nextRunAt: now.subtract(const Duration(seconds: 30)),
        hosts: const ['offline-host'],
      );
      await RunbookSchedulesDao.upsert(s);

      await scheduler().tick(awaitExecutions: true);

      final runs = await RunbookRunsDao.getBySchedule(s.id);
      expect(runs.single.status, RunbookRunStatus.failed);
      expect(runs.single.error, contains('未连接'));
    });

    test('变量未配置：拒绝执行并说明缺哪个变量', () async {
      final s = _schedule(
        createdAt: now.subtract(const Duration(minutes: 3)),
        intervalSeconds: 60,
        nextRunAt: now.subtract(const Duration(seconds: 30)),
      );
      await RunbookSchedulesDao.upsert(s);

      await scheduler(runbook: _runbook(content: 'echo {{msg}}'))
          .tick(awaitExecutions: true);

      expect(executor.commands, isEmpty);
      final runs = await RunbookRunsDao.getBySchedule(s.id);
      expect(runs.single.status, RunbookRunStatus.failed);
      expect(runs.single.error, contains('{{msg}}'));
    });

    test('Agent 类型：started 与 busy 分别落库', () async {
      final s = _schedule(
        createdAt: now.subtract(const Duration(minutes: 3)),
        intervalSeconds: 60,
        nextRunAt: now.subtract(const Duration(seconds: 30)),
      );
      await RunbookSchedulesDao.upsert(s);
      await scheduler(
        runbook: _runbook(type: RunbookType.agent, content: '检查磁盘'),
      ).tick(awaitExecutions: true);
      var runs = await RunbookRunsDao.getBySchedule(s.id);
      expect(runs.single.status, RunbookRunStatus.started);

      now = now.add(const Duration(minutes: 2));
      final stored = await RunbookSchedulesDao.getById(s.id);
      stored!.nextRunAt = now.subtract(const Duration(seconds: 10));
      await RunbookSchedulesDao.upsert(stored);
      await scheduler(
        runbook: _runbook(type: RunbookType.agent, content: '检查磁盘'),
        agentOutcome: AgentStartOutcome.busy,
      ).tick(awaitExecutions: true);
      runs = await RunbookRunsDao.getBySchedule(s.id);
      expect(runs.first.status, RunbookRunStatus.failed);
      expect(runs.first.error, contains('正在执行'));
    });

    test('通知：成功与跳过都会调用通知器', () async {
      final s = _schedule(
        createdAt: now.subtract(const Duration(hours: 1)),
        intervalSeconds: 60,
        nextRunAt: now.subtract(const Duration(minutes: 10)),
        catchUp: false,
        notify: true,
      );
      await RunbookSchedulesDao.upsert(s);
      await scheduler().tick(awaitExecutions: true);
      expect(notified.single.status, RunbookRunStatus.skipped);
      expect(notified.single.notified, isTrue);
      var storedRuns = await RunbookRunsDao.getBySchedule(s.id);
      expect(storedRuns.single.notified, isTrue);

      // 关掉第一条，避免第二次 tick 又补一条跳过记录
      await RunbookSchedulesDao.setEnabled(s.id, false);
      now = now.add(const Duration(minutes: 5));
      final s2 = _schedule(
        id: 'sch2',
        createdAt: now.subtract(const Duration(minutes: 3)),
        intervalSeconds: 60,
        nextRunAt: now.subtract(const Duration(seconds: 30)),
        notify: true,
      );
      await RunbookSchedulesDao.upsert(s2);
      await scheduler().tick(awaitExecutions: true);
      expect(notified.length, 2);
      expect(notified.last.status, RunbookRunStatus.success);
      expect(notified.last.notified, isTrue);
      storedRuns = await RunbookRunsDao.getBySchedule(s2.id);
      expect(storedRuns.single.notified, isTrue);
    });

    test('启动时把遗留 running 记录标记 failed', () async {
      final s = _schedule(
        createdAt: now.subtract(const Duration(minutes: 5)),
        intervalSeconds: 3600,
        nextRunAt: now.add(const Duration(minutes: 30)),
      );
      await RunbookSchedulesDao.upsert(s);
      await RunbookRunsDao.insert(RunbookRunRecord(
        id: 'run-stale',
        scheduleId: s.id,
        runbookId: 'rb1',
        startedAt: now.subtract(const Duration(hours: 1)),
        status: RunbookRunStatus.running,
      ));

      final svc = scheduler();
      svc.start();
      // start() 内部异步收口，等待 DB 更新落盘
      await Future<void>.delayed(const Duration(milliseconds: 50));
      svc.stop();

      final runs = await RunbookRunsDao.getBySchedule(s.id);
      expect(runs.single.status, RunbookRunStatus.failed);
      expect(runs.single.success, isFalse);
      expect(runs.single.error, isNotNull);
    });

    test('通知失败时 notified 保持 false 并落库', () async {      final s = _schedule(
        createdAt: now.subtract(const Duration(minutes: 3)),
        intervalSeconds: 60,
        nextRunAt: now.subtract(const Duration(seconds: 30)),
        notify: true,
      );
      await RunbookSchedulesDao.upsert(s);
      await scheduler(notifyResult: false).tick(awaitExecutions: true);

      expect(notified.single.notified, isFalse);
      final runs = await RunbookRunsDao.getBySchedule(s.id);
      expect(runs.single.status, RunbookRunStatus.success);
      expect(runs.single.notified, isFalse);
    });

    test('手动 runNow 可带审批执行写命令', () async {
      final s = _schedule(
        createdAt: now,
        intervalSeconds: 3600,
        nextRunAt: now.add(const Duration(hours: 1)),
      );
      await RunbookSchedulesDao.upsert(s);
      final sc = scheduler(runbook: _runbook(content: 'touch /tmp/a'));

      var record = await sc.runNow(s);
      expect(record.status, RunbookRunStatus.pendingApproval);

      record = await sc.runNow(s, approved: true);
      expect(record.status, RunbookRunStatus.success);
      expect(executor.commands, hasLength(1));
    });

    test('全自动档也不执行 blocked 级命令', () async {
      // 定时任务是无人值守的：用户"事先选了全自动"不能成为放行删根命令的
      // 理由 —— 没有人在旁边能拦住它。口径与 local_exec、多机入口一致。
      final s = _schedule(
        createdAt: now,
        intervalSeconds: 3600,
        nextRunAt: now.add(const Duration(hours: 1)),
        mode: AgentPermissionMode.fullAuto,
      );
      await RunbookSchedulesDao.upsert(s);
      final sc = scheduler(runbook: _runbook(content: 'rm -rf /'));

      final record = await sc.runNow(s, approved: true);
      expect(record.status, RunbookRunStatus.failed);
      expect(record.error, contains('blocked'));
      expect(executor.commands, isEmpty, reason: 'blocked 命令不得派发到任何主机');
    });

    test('封网期内修改性命令被拒绝，只读命令仍放行', () async {
      // 构造一个"当前小时不在窗口内"的配置：窗口 = 下一小时起 1 小时
      final h = DateTime.now().hour;
      await ChangeWindowService.save(ChangeWindowConfig(
        enabled: true,
        startHour: (h + 1) % 24,
        endHour: (h + 2) % 24,
      ));
      addTearDown(() => ChangeWindowService.save(const ChangeWindowConfig()));

      final s = _schedule(
        createdAt: now,
        intervalSeconds: 3600,
        nextRunAt: now.add(const Duration(hours: 1)),
      );
      await RunbookSchedulesDao.upsert(s);

      final writeSc = scheduler(runbook: _runbook(content: 'touch /tmp/a'));
      final writeRecord = await writeSc.runNow(s, approved: true);
      expect(writeRecord.status, RunbookRunStatus.failed);
      expect(writeRecord.error, contains('封网期'));
      expect(executor.commands, isEmpty);

      // 只读命令不受封网期影响 —— 否则封网期里连排查都做不了
      final readSc = scheduler(runbook: _runbook(content: 'ls /tmp'));
      final readRecord = await readSc.runNow(s, approved: true);
      expect(readRecord.status, RunbookRunStatus.success);
      expect(executor.commands, hasLength(1));
    });
  });

  group('持久化', () {
    test('schedule 往返与更新 nextRun', () async {
      final s = _schedule(
        createdAt: now,
        intervalSeconds: 120,
        variables: const {'msg': 'hi'},
        notify: true,
        catchUp: false,
        mode: AgentPermissionMode.auto,
      );
      await RunbookSchedulesDao.upsert(s);
      var loaded = await RunbookSchedulesDao.getById('sch1');
      expect(loaded!.variables['msg'], 'hi');
      expect(loaded.catchUp, isFalse);
      expect(loaded.notify, isTrue);
      expect(loaded.permissionMode, AgentPermissionMode.auto);
      expect(loaded.hostIds, ['h1']);

      await RunbookSchedulesDao.updateRunState('sch1',
          lastRunAt: now, nextRunAt: now.add(const Duration(minutes: 2)));
      loaded = await RunbookSchedulesDao.getById('sch1');
      expect(loaded!.lastRunAt, now);
      expect(loaded.nextRunAt, now.add(const Duration(minutes: 2)));

      final json = RunbookSchedule.fromJson(loaded.toJson());
      expect(json.id, loaded.id);
      expect(json.variables['msg'], 'hi');
    });

    test('删除 schedule 同时删除运行历史', () async {
      final s = _schedule(createdAt: now, intervalSeconds: 60);
      await RunbookSchedulesDao.upsert(s);
      await RunbookRunsDao.insert(RunbookRunRecord(
        id: 'r1',
        scheduleId: s.id,
        runbookId: s.runbookId,
        startedAt: now,
        finishedAt: now,
        success: true,
        status: RunbookRunStatus.success,
      ));
      await RunbookSchedulesDao.delete(s.id);
      expect(await RunbookSchedulesDao.getById(s.id), isNull);
      expect(await RunbookRunsDao.getBySchedule(s.id), isEmpty);
    });
  });
}
