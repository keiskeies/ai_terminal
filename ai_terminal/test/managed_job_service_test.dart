import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:ai_terminal/models/managed_job.dart';
import 'package:ai_terminal/services/command_executor.dart';
import 'package:ai_terminal/services/daos.dart';
import 'package:ai_terminal/services/managed_job_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _jobsTable = '''
  CREATE TABLE managed_jobs (
    id TEXT PRIMARY KEY,
    hostId TEXT NOT NULL,
    taskId TEXT,
    command TEXT NOT NULL,
    description TEXT,
    pid INTEGER,
    logPath TEXT,
    exitPath TEXT,
    status TEXT NOT NULL,
    exitCode INTEGER,
    startedAt INTEGER NOT NULL,
    finishedAt INTEGER,
    expiresAt INTEGER,
    platform TEXT NOT NULL DEFAULT 'posix'
  )
''';

/// 以内存状态模拟一个 POSIX 远端：
/// 状态轮询看 [_running]/[_exitCode]，取消记录 [_cancelled]。
class _FakePosixExecutor implements CommandExecutor {
  _FakePosixExecutor({this.exitCodeOnPoll});

  bool running = true;
  int? exitCodeOnPoll;
  bool cancelled = false;
  String logContent = 'line1\nline2\n';
  String? writtenScript;
  int pollCount = 0;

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
  }) async {
    if (command.contains('mkdir -p')) return _ok('');
    if (command.contains('setsid') || command.contains('nohup')) {
      return _ok('JOBNPID:4242\n');
    }
    return _ok('');
  }

  @override
  Future<CommandResult> writeFileViaPty({
    required String path,
    required Uint8List content,
    bool useSudo = false,
    Duration timeout = const Duration(seconds: 30),
    Completer<void>? cancelToken,
  }) async {
    writtenScript = String.fromCharCodes(content);
    return _ok('');
  }

  @override
  Future<String> runOnce(String command,
      {Duration timeout = const Duration(seconds: 5)}) async {
    if (command.contains(r'printf %s "$HOME"')) return '/home/test';
    if (command.contains('uname -s')) return 'Linux';
    if (command.contains('-mtime +') || command.contains('find ')) return '';
    if (command.contains('tail -n')) return logContent;
    if (command.contains('kill -TERM') || command.contains('kill -KILL')) {
      cancelled = true;
      running = false;
      return '';
    }
    if (command.contains('job.exit')) {
      pollCount++;
      final code = exitCodeOnPoll;
      if (!running && code != null) return 'EXIT:$code';
      if (running) return 'RUNNING';
      return 'LOST';
    }
    return '';
  }

  static CommandResult _ok(String stdout) => CommandResult(
        stdout: stdout,
        stderr: '',
        exitCode: 0,
        duration: Duration.zero,
      );
}

/// 以内存状态模拟一个 Windows 远端：
/// 解析 PowerShell `-EncodedCommand`，按脚本关键字返回 USERPROFILE / pid / 状态。
class _FakeWindowsExecutor implements CommandExecutor {
  _FakeWindowsExecutor({this.exitCodeOnPoll});

  bool running = true;
  int? exitCodeOnPoll;
  bool cancelled = false;
  String logContent = 'win line1\nwin line2\n';
  String? lastStartScript;

  static String _decode(String command) {
    final idx = command.indexOf('-EncodedCommand ');
    if (idx < 0) return command;
    final b64 = command.substring(idx + '-EncodedCommand '.length).trim();
    try {
      final bytes = base64Decode(b64);
      final units = <int>[];
      for (var i = 0; i + 1 < bytes.length; i += 2) {
        units.add(bytes[i] | (bytes[i + 1] << 8));
      }
      return String.fromCharCodes(units);
    } catch (_) {
      return command;
    }
  }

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
  }) async {
    final script = _decode(command);
    if (script.contains('Start-Process')) {
      lastStartScript = script;
      return _ok('JOBPID:9001\r\n');
    }
    return _ok('');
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
    if (command.contains('uname -s')) return '';
    final script = _decode(command);
    if (script.contains(r'$env:OS')) return 'Windows_NT\r\n';
    if (script.contains('USERPROFILE')) return r'C:\Users\tester' '\r\n';
    // 日志脚本先出现 "$all = @()"；轮询脚本才会走 Test-Path 分支
    if (script.contains(r'$all = @()')) return logContent;
    if (script.contains('Test-Path -LiteralPath')) {
      if (!running && exitCodeOnPoll != null) return 'EXIT:$exitCodeOnPoll';
      return running ? 'RUNNING' : 'LOST';
    }
    if (script.contains('Get-Content -LiteralPath')) return logContent;
    if (script.contains('taskkill')) {
      cancelled = true;
      running = false;
      return '';
    }
    return '';
  }

  static CommandResult _ok(String stdout) => CommandResult(
        stdout: stdout,
        stderr: '',
        exitCode: 0,
        duration: Duration.zero,
      );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Database db;

  setUp(() async {
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath,
        options: OpenDatabaseOptions(singleInstance: false));
    await db.execute(_jobsTable);
    ManagedJobsDao.databaseOverride = db;
    await ManagedJobsDao.loadCache();
  });

  tearDown(() async {
    ManagedJobsDao.databaseOverride = null;
    await db.close();
  });

  Future<ManagedJob> startFake(
    ManagedJobService service,
    _FakePosixExecutor exec, {
    String command = 'sleep 30; echo done',
    int? timeoutSeconds,
  }) {
    return service.start(
      hostId: 'h1',
      taskId: 't1',
      command: command,
      description: '测试作业',
      executor: exec,
      isLocal: false,
      timeoutSeconds: timeoutSeconds,
    );
  }

  test('启动 POSIX 作业：返回 pid、写脚本、落库并进入 running', () async {
    final exec = _FakePosixExecutor();
    final service = ManagedJobService();
    final job = await startFake(service, exec);

    expect(job.id.startsWith('job_'), isTrue);
    expect(job.pid, 4242);
    expect(job.status, ManagedJobStatus.running);
    expect(job.platform, 'posix');
    expect(job.logPath, contains('/home/test/.ai_terminal/jobs/${job.id}'));
    expect(exec.writtenScript, contains('sleep 30; echo done'));
    expect(exec.writtenScript, contains(r'echo $?'));

    final persisted = await ManagedJobsDao.getById(job.id);
    expect(persisted, isNotNull);
    expect(persisted!.taskId, 't1');
    expect(persisted.pid, 4242);
  });

  test('极短命令启动后立即带退出码：直接判定 exited', () async {
    final exec = _FakePosixExecutor(exitCodeOnPoll: 0);
    exec.running = false;
    final job = await startFake(
        ManagedJobService(), exec,
        command: 'echo done');

    expect(job.status, ManagedJobStatus.exited);
    expect(job.exitCode, 0);
    final persisted = await ManagedJobsDao.getById(job.id);
    expect(persisted!.status, ManagedJobStatus.exited);
    expect(persisted.exitCode, 0);
  });

  test('轮询：running → exit 7 记为 failed 并落 finishedAt', () async {
    final exec = _FakePosixExecutor();
    final service = ManagedJobService(maxPerHost: 5);
    final job = await startFake(service, exec);

    var latest = await service.refresh(job, executor: exec);
    expect(latest.status, ManagedJobStatus.running);

    exec.running = false;
    exec.exitCodeOnPoll = 7;
    latest = await service.refresh(job, executor: exec);
    expect(latest.status, ManagedJobStatus.failed);
    expect(latest.exitCode, 7);
    expect(latest.finishedAt, isNotNull);
  });

  test('状态 LOST：进程消失且没有退出码文件', () async {
    final exec = _FakePosixExecutor();
    final service = ManagedJobService();
    final job = await startFake(service, exec);

    exec.running = false;
    exec.exitCodeOnPoll = null;
    final latest = await service.refresh(job, executor: exec);
    expect(latest.status, ManagedJobStatus.lost);
  });

  test('日志只回尾部并截断到 8000 字符', () async {
    final exec = _FakePosixExecutor();
    final service = ManagedJobService();
    final job = await startFake(service, exec);

    exec.logContent = List.generate(500, (i) => 'line $i').join('\n');
    final logs = await service.logs(job, executor: exec, tail: 50);
    expect(logs.length, lessThanOrEqualTo(8000));

    exec.logContent = 'x' * 20000;
    final big = await service.logs(job, executor: exec, tail: 400);
    expect(big.length, lessThanOrEqualTo(8100));
    expect(big, contains('已截断'));
  });

  test('取消作业：发送 TERM 并落 cancelled', () async {
    final exec = _FakePosixExecutor();
    final service = ManagedJobService();
    final job = await startFake(service, exec);

    final cancelled = await service.cancel(job, executor: exec);
    expect(exec.cancelled, isTrue);
    expect(cancelled.status, ManagedJobStatus.cancelled);
    expect(cancelled.finishedAt, isNotNull);
  });

  test('每主机并发上限：达到后拒绝启动并给出可操作提示', () async {
    final exec = _FakePosixExecutor();
    final service = ManagedJobService(maxPerHost: 1);
    await startFake(service, exec);

    await expectLater(
      startFake(service, exec),
      throwsA(isA<ManagedJobException>().having(
          (e) => e.message, 'message', contains('上限'))),
    );
  });

  test('过期作业清理：DB 行被删除', () async {
    final service = ManagedJobService();
    final old = ManagedJob(
      id: 'job_old',
      hostId: 'h1',
      command: 'true',
      status: ManagedJobStatus.exited,
      startedAt: DateTime.now().subtract(const Duration(days: 10)),
      finishedAt: DateTime.now().subtract(const Duration(days: 10)),
      expiresAt: DateTime.now().subtract(const Duration(days: 3)),
    );
    await ManagedJobsDao.upsert(old);
    final removed = await service.cleanupExpired();
    expect(removed, 1);
    expect(await ManagedJobsDao.getById('job_old'), isNull);
  });

  test('Windows 平台：Start-Process 包装并可从 exit 文件收口', () async {
    final exec = _FakeWindowsExecutor();
    final service = ManagedJobService();
    final job = await service.start(
      hostId: 'win1',
      command: 'Write-Output hi',
      executor: exec,
      isLocal: false,
    );
    expect(job.platform, 'windows');
    expect(job.pid, 9001);
    expect(job.logPath, contains(r'job.out'));
    expect(job.exitPath, contains(r'job.exit'));
    expect(exec.lastStartScript, contains('Start-Process'));
    expect(exec.lastStartScript, contains('-RedirectStandardOutput'));

    var latest = await service.refresh(job, executor: exec);
    expect(latest.status, ManagedJobStatus.running);

    exec.running = false;
    exec.exitCodeOnPoll = 0;
    latest = await service.refresh(job, executor: exec);
    expect(latest.status, ManagedJobStatus.exited);
    expect(latest.exitCode, 0);

    final logs = await service.logs(job, executor: exec);
    expect(logs, contains('win line1'));
  });

  test('断线重连：新执行器仍能读取退出码与日志', () async {
    final first = _FakePosixExecutor();
    final service = ManagedJobService();
    final job = await startFake(service, first);

    // 模拟断线后重连：作业状态全在远端文件，换一个执行器实例即可恢复
    final reconnected = _FakePosixExecutor()
      ..running = false
      ..exitCodeOnPoll = 0
      ..logContent = 'after reconnect\n';
    final latest = await service.refresh(job, executor: reconnected);
    expect(latest.status, ManagedJobStatus.exited);
    expect(latest.exitCode, 0);
    final logs = await service.logs(job, executor: reconnected);
    expect(logs, contains('after reconnect'));
  });

  test('本地守护超时：到点自动取消作业', () async {
    final exec = _FakePosixExecutor();
    final service = ManagedJobService();
    addTearDown(service.disposeTimers);
    final job = await startFake(service, exec, timeoutSeconds: 1);
    expect(job.isActive, isTrue);

    await Future<void>.delayed(const Duration(milliseconds: 1200));
    // cancel 内部先 TERM，再等 900ms 宽限判断是否升级 KILL
    await Future<void>.delayed(const Duration(milliseconds: 1300));
    final stored = await ManagedJobsDao.getById(job.id);
    expect(stored!.status, ManagedJobStatus.cancelled);
    expect(exec.cancelled, isTrue);
  });

  test('模型 JSON 往返与摘要行', () {    final job = ManagedJob(
      id: 'job_1',
      hostId: 'h1',
      taskId: 't1',
      command: 'rsync -a a b',
      description: '同步',
      pid: 99,
      logPath: '/tmp/log',
      exitPath: '/tmp/exit',
      status: ManagedJobStatus.failed,
      exitCode: 7,
      startedAt: DateTime.utc(2026, 12, 4),
      finishedAt: DateTime.utc(2026, 12, 4, 0, 1),
      platform: 'posix',
    );
    final round = ManagedJob.fromJson(job.toJson());
    expect(round.id, job.id);
    expect(round.status, ManagedJobStatus.failed);
    expect(round.exitCode, 7);
    expect(round.finishedAt, job.finishedAt);
    expect(round.isActive, isFalse);
    expect(job.toSummaryLine(), contains('job_1'));
    expect(job.toSummaryLine(), contains('exit=7'));
  });
}
