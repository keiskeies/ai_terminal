import 'dart:convert';
import 'dart:io';
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:ai_terminal/core/db_init.dart';
import 'package:ai_terminal/models/change_record.dart';
import 'package:ai_terminal/services/agent_tool.dart';
import 'package:ai_terminal/services/change_record_service.dart';
import 'package:ai_terminal/services/command_executor.dart';
import 'package:ai_terminal/services/daos.dart';
import 'package:ai_terminal/services/task_rollback.dart';
import 'package:ai_terminal/utils/tool_args_parser.dart';

class _MockExecutor implements CommandExecutor {
  String? lastCommand;

  @override
  bool get isConnected => true;

  @override
  Stream<String> get output => const Stream.empty();

  @override
  void execute(String command) {}

  @override
  Future<CommandResult> executeAndWait(
    String command, {
    Duration timeout = const Duration(seconds: 60),
    Completer<void>? cancelToken,
    String? sudoPassword,
    Future<String?> Function(String prompt)? onInteractivePrompt,
  }) async {
    lastCommand = command;
    return CommandResult(
      stdout: 'ok',
      stderr: '',
      exitCode: 0,
      duration: const Duration(milliseconds: 10),
    );
  }

  @override
  Future<String> runOnce(String command,
          {Duration timeout = const Duration(seconds: 5)}) async =>
      '';

  @override
  Future<CommandResult> writeFileViaPty({
    required String path,
    required Uint8List content,
    bool useSudo = false,
    Duration timeout = const Duration(seconds: 30),
    Completer<void>? cancelToken,
  }) async {
    return CommandResult(
      stdout: '',
      stderr: 'unsupported',
      exitCode: -1,
      duration: Duration.zero,
      failureKind: CommandFailureKind.unknown,
    );
  }

  @override
  void writeToTerminal(String data) {}
}

/// 按预设结果应答的执行器（可模拟失败 / 抛异常 / 断连）
class _StubExecutor implements CommandExecutor {
  _StubExecutor({this.result, this.throwError, this.connected = true});

  final CommandResult? result;
  final Object? throwError;
  final bool connected;
  int calls = 0;
  String? lastCommand;

  @override
  bool get isConnected => connected;

  @override
  Stream<String> get output => const Stream.empty();

  @override
  void execute(String command) {}

  @override
  Future<CommandResult> executeAndWait(
    String command, {
    Duration timeout = const Duration(seconds: 60),
    Completer<void>? cancelToken,
    String? sudoPassword,
    Future<String?> Function(String prompt)? onInteractivePrompt,
  }) async {
    calls++;
    lastCommand = command;
    final e = throwError;
    if (e != null) throw e;
    return result ??
        CommandResult(
          stdout: 'ok',
          stderr: '',
          exitCode: 0,
          duration: const Duration(milliseconds: 5),
        );
  }

  @override
  Future<String> runOnce(String command,
          {Duration timeout = const Duration(seconds: 5)}) async =>
      '';

  @override
  Future<CommandResult> writeFileViaPty({
    required String path,
    required Uint8List content,
    bool useSudo = false,
    Duration timeout = const Duration(seconds: 30),
    Completer<void>? cancelToken,
  }) async =>
      CommandResult(
        stdout: '',
        stderr: 'unsupported',
        exitCode: -1,
        duration: Duration.zero,
        failureKind: CommandFailureKind.unknown,
      );

  @override
  void writeToTerminal(String data) {}
}

/// 写库必失败的假 Database：模拟磁盘满 / 库被锁等落库失败。
///
/// 读路径（query，供 getById 查记录）必须委托真实库：applyRollbackOutcome
/// 现在先 `getById` 再 `upsert`，若读也被挡坏就测不到"写失败"这一环。
class _ThrowingDatabase implements Database {
  _ThrowingDatabase(this.inner);

  final Database inner;
  int insertAttempts = 0;

  @override
  Future<List<Map<String, Object?>>> query(
    String table, {
    bool? distinct,
    List<String>? columns,
    String? where,
    List<Object?>? whereArgs,
    String? groupBy,
    String? having,
    String? orderBy,
    int? limit,
    int? offset,
  }) =>
      inner.query(
        table,
        distinct: distinct,
        columns: columns,
        where: where,
        whereArgs: whereArgs,
        groupBy: groupBy,
        having: having,
        orderBy: orderBy,
        limit: limit,
        offset: offset,
      );

  @override
  Future<int> insert(
    String table,
    Map<String, Object?> values, {
    String? nullColumnHack,
    ConflictAlgorithm? conflictAlgorithm,
  }) async {
    insertAttempts++;
    throw StateError('模拟写库失败');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// 只对指定记录 id 的写入抛错，其余（含读路径 query）委托真实库：
/// 用来验证 applyOutcomes 的逐条隔离（一条写失败不影响其余）
class _FailOnIdDatabase implements Database {
  _FailOnIdDatabase(this.inner, this.failId);

  final Database inner;
  final String failId;
  int failedAttempts = 0;

  @override
  Future<List<Map<String, Object?>>> query(
    String table, {
    bool? distinct,
    List<String>? columns,
    String? where,
    List<Object?>? whereArgs,
    String? groupBy,
    String? having,
    String? orderBy,
    int? limit,
    int? offset,
  }) =>
      inner.query(
        table,
        distinct: distinct,
        columns: columns,
        where: where,
        whereArgs: whereArgs,
        groupBy: groupBy,
        having: having,
        orderBy: orderBy,
        limit: limit,
        offset: offset,
      );

  @override
  Future<int> insert(
    String table,
    Map<String, Object?> values, {
    String? nullColumnHack,
    ConflictAlgorithm? conflictAlgorithm,
  }) async {
    if (values['id'] == failId) {
      failedAttempts++;
      throw StateError('模拟写账失败: $failId');
    }
    return inner.insert(table, values, conflictAlgorithm: conflictAlgorithm);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  // 本文件后段用内存 sqlite 验证落库/落账；前置初始化对前面的纯逻辑用例无副作用
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  group('ChangeRecordService', () {
    test('classifies sudo service commands correctly', () {
      expect(
        ChangeRecordService.inferType('sudo systemctl restart nginx'),
        ChangeType.restartService,
      );
      expect(
        ChangeRecordService.inferType('sudo systemctl start nginx'),
        ChangeType.startService,
      );
      expect(
        ChangeRecordService.inferType('sudo apt install nginx'),
        ChangeType.install,
      );
      expect(
        ChangeRecordService.inferType('sudo cp /tmp/a /etc/a'),
        ChangeType.fileOperation,
      );
    });

    test('builds rollback commands and preserves sudo', () {
      expect(
        ChangeRecordService.buildRollbackCommand(
          'sudo apt install nginx',
          ChangeType.install,
        ),
        'sudo apt remove nginx',
      );
      expect(
        ChangeRecordService.buildRollbackCommand(
          'sudo systemctl start nginx',
          ChangeType.startService,
        ),
        'sudo systemctl stop nginx',
      );
      expect(
        ChangeRecordService.buildRollbackCommand(
          'systemctl stop nginx',
          ChangeType.stopService,
        ),
        'systemctl start nginx',
      );
    });

    test('describes file tool changes for the ledger', () {
      // 台账判定不再有工具名清单，改由 AgentTool.kind 派生
      final registry = AgentToolRegistry();
      expect(registry.isChangeRecordingTool('file_write'), isTrue);
      expect(registry.isChangeRecordingTool('sftp_download'), isTrue);
      expect(registry.isChangeRecordingTool('cert_check'), isFalse);
      // exec_command 不是工具，走 shell 台账分支
      expect(registry.isChangeRecordingTool('exec_command'), isFalse);
      expect(
        ChangeRecordService.describeFileToolChange(
          'file_write',
          const ToolArgs({'path': '/etc/nginx/nginx.conf'}),
        ),
        'file_write /etc/nginx/nginx.conf',
      );
      expect(
        ChangeRecordService.describeFileToolChange(
          'file_patch',
          const ToolArgs({'path': '/etc/hosts'}),
        ),
        'file_patch /etc/hosts',
      );
      expect(
        ChangeRecordService.describeFileToolChange(
          'sftp_upload',
          const ToolArgs({'local': 'dist/app.js', 'remote': '/var/www/app.js'}),
        ),
        'sftp_upload dist/app.js -> /var/www/app.js',
      );
      expect(
        ChangeRecordService.describeFileToolChange(
          'upload_to',
          const ToolArgs({'hostId': 'web-02', 'remote': '/tmp/a'}),
        ),
        'upload_to web-02:/tmp/a',
      );
      expect(
        ChangeRecordService.describeFileToolChange(
          'sftp_download',
          const ToolArgs(
              {'remote': '/var/log/app.log', 'local': '/tmp/app.log'}),
        ),
        'sftp_download /var/log/app.log -> /tmp/app.log',
      );
      expect(
        ChangeRecordService.describeFileToolChange(
          'file_sync',
          const ToolArgs(
              {'localDir': '/local/story', 'remoteDir': '/remote/story'}),
        ),
        'file_sync /local/story -> /remote/story',
      );
    });

    test('change-recording set is derived from tool kind', () {
      final registry = AgentToolRegistry();
      final recording = registry.changeRecordingToolNames.toSet();
      expect(
        recording.containsAll({
          'file_write',
          'file_patch',
          'sftp_upload',
          'sftp_download',
          'file_sync',
        }),
        isTrue,
      );
      // 只读工具与"改产物目录但不产生可回滚文件变更"的构建工具不进台账
      expect(recording.contains('cert_check'), isFalse);
      expect(recording.contains('project_analyze'), isFalse);
      expect(recording.contains('build_project'), isFalse);
      expect(recording.contains('package_project'), isFalse);
    });

    test('executeRollback runs the rollback command through executor',
        () async {
      final executor = _MockExecutor();
      final record = ChangeRecord(
        id: 'record-1',
        hostId: 'web-01',
        command: 'sudo apt install nginx',
        type: ChangeType.install,
        rollbackCommand: 'sudo apt remove nginx',
        timestamp: DateTime.now(),
        success: true,
      );

      final result =
          await ChangeRecordService.executeRollback(record, executor);

      expect(result, isNotNull);
      expect(result!.success, isTrue);
      expect(executor.lastCommand, 'sudo apt remove nginx');
    });

    test('restart/file/permission have no auto rollback', () {
      expect(
        ChangeRecordService.buildRollbackCommand(
          'sudo systemctl restart nginx',
          ChangeType.restartService,
        ),
        isNull,
      );
      expect(
        ChangeRecordService.buildRollbackCommand(
          'sudo chmod 777 /etc/nginx',
          ChangeType.permission,
        ),
        isNull,
      );
    });
  });

  group('本机文件还原', () {
    late Directory sandbox;
    setUp(() async {
      sandbox = await Directory.systemTemp.createTemp('ai_restore_');
      sandbox = Directory(await sandbox.resolveSymbolicLinks());
    });
    tearDown(() async {
      try {
        await sandbox.delete(recursive: true);
      } catch (_) {}
    });

    ChangeRecord rec({required String from, required String to}) =>
        ChangeRecord(
          id: 'rec-${DateTime.now().microsecondsSinceEpoch}',
          hostId: 'local',
          command: 'local_file_delete $to',
          type: ChangeType.fileOperation,
          localRestoreFrom: from,
          localRestoreTo: to,
          timestamp: DateTime.now(),
          success: true,
        );

    test('可回滚性不依赖 rollbackCommand', () {
      final r = rec(from: '/tmp/a', to: '/tmp/b');
      expect(r.rollbackCommand, isNull);
      expect(r.isRollbackable, isTrue);
      expect(r.isLocalFileRestore, isTrue);
      expect(r.rollbackHint, contains('/tmp/b'));
      expect(
          ChangeRecord(
            id: 'x',
            hostId: 'h',
            command: 'apt install nginx',
            type: ChangeType.install,
            timestamp: DateTime.now(),
            success: true,
          ).isRollbackable,
          isFalse);
    });

    test('从回收区移回原位，且完全不经过 executor', () async {
      final copy = File('${sandbox.path}/trash_copy.txt')
        ..writeAsStringSync('original content');
      final target = '${sandbox.path}/project/app.conf';

      final executor = _MockExecutor();
      final result = await ChangeRecordService.executeRollback(
        rec(from: copy.path, to: target),
        executor,
      );

      expect(result, isNotNull);
      expect(result!.success, isTrue, reason: result.stderr);
      expect(File(target).readAsStringSync(), 'original content');
      expect(executor.lastCommand, isNull,
          reason: '本机还原绝不能把 mv 丢给 executor —— SSH 会话里那会打到远端机器');
      // 副本保留：同一条记录要能反复还原
      expect(copy.existsSync(), isTrue);
    });

    test('executor 传 null 也能还原本机文件', () async {
      final copy = File('${sandbox.path}/bak')..writeAsStringSync('v1');
      final target = '${sandbox.path}/cfg';

      final result = await ChangeRecordService.executeRollback(
        rec(from: copy.path, to: target),
        null,
      );
      expect(result!.success, isTrue);
      expect(File(target).readAsStringSync(), 'v1');
    });

    test('目标已存在时先另存再还原，不静默覆盖', () async {
      final copy = File('${sandbox.path}/bak')..writeAsStringSync('old');
      final target = File('${sandbox.path}/cfg')
        ..writeAsStringSync('user edits');

      final result = await ChangeRecordService.executeRollback(
        rec(from: copy.path, to: target.path),
        null,
      );
      expect(result!.success, isTrue);
      expect(target.readAsStringSync(), 'old');
      final displaced = sandbox
          .listSync()
          .whereType<File>()
          .where((f) => f.path.contains('.displaced.'));
      expect(displaced, hasLength(1), reason: '用户改出来的内容必须留得住');
      expect(displaced.single.readAsStringSync(), 'user edits');
    });

    test('副本丢失时失败且不碰目标', () async {
      final target = File('${sandbox.path}/cfg')..writeAsStringSync('keep me');
      final result = await ChangeRecordService.executeRollback(
        rec(from: '${sandbox.path}/nope.bak', to: target.path),
        null,
      );
      expect(result!.success, isFalse);
      expect(result.stderr, contains('副本已不存在'));
      expect(target.readAsStringSync(), 'keep me');
    });

    test('目录整体放回原位', () async {
      final trashDir = Directory('${sandbox.path}/trash/run')
        ..createSync(recursive: true);
      File('${trashDir.path}/inner.txt').writeAsStringSync('i');
      final target = '${sandbox.path}/restored/dir';

      final result = await ChangeRecordService.executeRollback(
        rec(from: trashDir.path, to: target),
        null,
      );
      expect(result!.success, isTrue, reason: result.stderr);
      expect(File('$target/inner.txt').readAsStringSync(), 'i');
      expect(Directory(trashDir.path).existsSync(), isFalse,
          reason: '目录用 rename 放回，回收区里不该再留一份');
    });

    test('目标父目录不存在时自动创建', () async {
      final copy = File('${sandbox.path}/bak')..writeAsStringSync('x');
      final deep = '${sandbox.path}/a/b/c/conf';

      final result = await ChangeRecordService.executeRollback(
        rec(from: copy.path, to: deep),
        null,
      );
      expect(result!.success, isTrue);
      expect(File(deep).readAsStringSync(), 'x');
    });
  });

  // ─────────────────────────────────────────────────────────────
  // 变更台账优化（v18）：输出摘要 / 目标规范化 / 文件工具作用对象
  // ─────────────────────────────────────────────────────────────

  group('buildOutputExcerpt 输出摘要', () {
    test('优先 stderr，stderr 空白时回落 stdout，都为空返回 null', () {
      expect(
        ChangeRecordService.buildOutputExcerpt('cmd', 'stdout text', 'stderr text'),
        'stderr text',
        reason: '失败诊断通常在 stderr，不能只记 stdout',
      );
      expect(
        ChangeRecordService.buildOutputExcerpt('cmd', 'stdout text', '   \n'),
        'stdout text',
      );
      expect(
        ChangeRecordService.buildOutputExcerpt('cmd', 'stdout text', null),
        'stdout text',
      );
      expect(ChangeRecordService.buildOutputExcerpt('cmd', null, null), isNull);
      expect(ChangeRecordService.buildOutputExcerpt('cmd', '  ', '  '), isNull);
      expect(ChangeRecordService.buildOutputExcerpt('cmd', '', null), isNull);
    });

    test('超长输出只保留尾部 ≤ 400 字符，并前置省略号', () {
      // 防回归：把 5 KB 输出整段落库，或只留头部而丢掉真正有诊断价值的尾部错误
      final long = 'HEAD_SENTINEL_9f3a '
          '${List.generate(5000, (i) => '${i % 10}').join()}';
      final result =
          ChangeRecordService.buildOutputExcerpt('make all', long, null);
      expect(result, isNotNull);
      expect(result!.length,
          lessThanOrEqualTo(ChangeRecordService.outputExcerptMaxChars));
      expect(result.startsWith('…'), isTrue);
      expect(result.substring(1), long.substring(long.length - 399),
          reason: '保留的必须是原文尾部，不能被改写');
      expect(result, isNot(contains('HEAD_SENTINEL_9f3a')),
          reason: '头部内容不应留在摘要里');
    });

    test('输出里的明文口令被脱敏（不落明文，保留键名）', () {
      final result = ChangeRecordService.buildOutputExcerpt(
        'mysql -h db -u root',
        'ERROR 1045: password=Hunter2Secret, retry with PASSWORD=AnotherSecret',
        null,
      );
      expect(result, isNotNull);
      expect(result, isNot(contains('Hunter2Secret')));
      expect(result, isNot(contains('AnotherSecret')));
      expect(result, contains('password=***'));
      expect(result, contains('***'));
    });

    test('敏感命令的输出整段省略，不落任何正文', () {
      // 防回归：`.aws/credentials` 的正文就是凭据，留任何片段都是泄漏
      final result = ChangeRecordService.buildOutputExcerpt(
        'cat ~/.aws/credentials',
        '[default]\naws_access_key_id = AKIAIOSFODNN7EXAMPLE\n'
            'aws_secret_access_key = wJalrXUtnFEMI/K7MDENG',
        null,
      );
      expect(result, isNotNull);
      expect(result, contains('敏感命令输出已省略'));
      expect(result, isNot(contains('AKIAIOSFODNN7EXAMPLE')));
      expect(result, isNot(contains('aws_secret_access_key')));
      expect(result, isNot(contains('[default]')));
    });

    test('先截尾部窗口再脱敏：窗口外的头部明文不进入结果', () {
      // 防回归：对 MB 级输出整段跑正则，或截断顺序反了导致头部残留/尾部口令漏脱敏
      final body = 'HEAD_SENTINEL_7c1d ${'a' * 3000} '
          'password=WindowSecretValue tail-end';
      final result =
          ChangeRecordService.buildOutputExcerpt('deploy --verbose', body, null);
      expect(result, isNotNull);
      expect(result!.length,
          lessThanOrEqualTo(ChangeRecordService.outputExcerptMaxChars));
      expect(result, isNot(contains('HEAD_SENTINEL_7c1d')));
      expect(result, isNot(contains('WindowSecretValue')));
      expect(result, contains('password=***'));
      expect(result, endsWith('tail-end'));
    });

    test('按 UTF-16 截尾时不把 emoji 切成孤立代理（半个字符）', () {
      // 防回归：substring 直接从低位代理开始，产出无法编码的半个 emoji
      for (final raw in [
        '😀' * 1500, // 3000 单元，偶数长度
        'a${'😀' * 1500}', // 3001 单元，奇数长度
        '⌘${'🚀' * 1200}ok ', // 混合 BMP 与代理对
      ]) {
        final result =
            ChangeRecordService.buildOutputExcerpt('echo $raw', raw, null);
        expect(result, isNotNull);
        expect(result!.length,
            lessThanOrEqualTo(ChangeRecordService.outputExcerptMaxChars));
        final units = result.codeUnits;
        for (var i = 0; i < units.length; i++) {
          final u = units[i];
          if (u >= 0xD800 && u <= 0xDBFF) {
            expect(i + 1 < units.length, isTrue, reason: '高位代理后必须有低位代理');
            expect(units[i + 1], inInclusiveRange(0xDC00, 0xDFFF),
                reason: '出现孤立的高位代理：emoji 被切成了半个');
            i++;
          } else {
            expect(u >= 0xDC00 && u <= 0xDFFF, isFalse,
                reason: '出现孤立的低位代理：emoji 被切成了半个');
          }
        }
        expect(result.runes.length, greaterThan(100), reason: '不能截得只剩零头');
      }
    });
  });

  group('sanitizeTargets 目标列表规范化', () {
    test('空输入与纯空白返回 null（不落空数组）', () {
      expect(ChangeRecordService.sanitizeTargets(null), isNull);
      expect(ChangeRecordService.sanitizeTargets([]), isNull);
      expect(ChangeRecordService.sanitizeTargets(['', '   ', '\t\n']), isNull);
    });

    test('去空、trim、保序去重', () {
      expect(
        ChangeRecordService.sanitizeTargets(
            [' /etc/a ', '', '/etc/b', '/etc/a', '  /etc/b']),
        ['/etc/a', '/etc/b'],
        reason: '去重后保留首次出现的顺序，展示才稳定',
      );
    });

    test('最多保留 10 项', () {
      final many = List.generate(15, (i) => '/t/$i');
      final out = ChangeRecordService.sanitizeTargets(many);
      expect(out, hasLength(ChangeRecordService.maxTargets));
      expect(out, List.generate(ChangeRecordService.maxTargets, (i) => '/t/$i'));
    });

    test('超长单项截成 ≤200 字符并保留尾部（路径结尾更有辨识度）', () {
      final long = '${'dir/' * 80}target.conf'; // 331 字符
      final out = ChangeRecordService.sanitizeTargets([long]);
      expect(out, isNotNull);
      final s = out!.single;
      expect(s.length, ChangeRecordService.maxTargetChars);
      expect(s.startsWith('…'), isTrue);
      expect(s.endsWith('target.conf'), isTrue);
      expect(s, '…${long.substring(long.length - 199)}');
    });
  });

  group('targetsForFileTool 文件工具作用对象', () {
    test('单路径工具取 path', () {
      for (final name in [
        'file_write',
        'file_patch',
        'local_file_write',
        'local_file_patch',
        'local_file_delete',
      ]) {
        expect(
          ChangeRecordService.targetsForFileTool(
              name, const ToolArgs({'path': '/etc/nginx/nginx.conf'})),
          ['/etc/nginx/nginx.conf'],
          reason: name,
        );
      }
    });

    test('本机移动同时取源与目标', () {
      expect(
        ChangeRecordService.targetsForFileTool('local_file_move',
            const ToolArgs({'path': '/a/old.conf', 'dst': '/a/new.conf'})),
        ['/a/old.conf', '/a/new.conf'],
        reason: '移动后两端都变了，只记一端会让用户漏看目标',
      );
    });

    test('传输/同步工具同时取本机侧与远端侧', () {
      expect(
        ChangeRecordService.targetsForFileTool('sftp_upload',
            const ToolArgs({'local': '/tmp/app.js', 'remote': '/var/www/app.js'})),
        ['/tmp/app.js', '/var/www/app.js'],
      );
      expect(
        ChangeRecordService.targetsForFileTool(
            'upload_to',
            const ToolArgs({
              'hostId': 'web-02',
              'local': '/tmp/app.js',
              'remote': '/var/www/app.js',
            })),
        ['/tmp/app.js', '/var/www/app.js'],
      );
      expect(
        ChangeRecordService.targetsForFileTool('sftp_download',
            const ToolArgs({'remote': '/var/log/app.log', 'local': 'C:/logs/app.log'})),
        ['C:/logs/app.log', '/var/log/app.log'],
      );
      expect(
        ChangeRecordService.targetsForFileTool('file_sync',
            const ToolArgs({'localDir': '/local/site', 'remoteDir': '/remote/site'})),
        ['/local/site', '/remote/site'],
      );
    });

    test('缺参或空白不加入结果', () {
      expect(
          ChangeRecordService.targetsForFileTool(
              'file_write', const ToolArgs({})),
          isEmpty);
      expect(
          ChangeRecordService.targetsForFileTool(
              'file_patch', const ToolArgs({'path': '   '})),
          isEmpty);
      expect(
        ChangeRecordService.targetsForFileTool('sftp_upload',
            const ToolArgs({'local': '  ', 'remote': '/var/www/a'})),
        ['/var/www/a'],
      );
      expect(
        ChangeRecordService.targetsForFileTool(
            'local_file_move', const ToolArgs({'path': '/a'})),
        ['/a'],
        reason: '缺 dst 时只记已有的 path，不记空串',
      );
      expect(
          ChangeRecordService.targetsForFileTool(
              'file_sync', const ToolArgs({})),
          isEmpty);
      expect(
          ChangeRecordService.targetsForFileTool(
              'exec_on', const ToolArgs({'command': 'ls'})),
          isEmpty,
          reason: '非文件类工具不产出作用对象');
    });
  });

  // ─────────────────────────────────────────────────────────────
  // 落库 / 落账 / 搜索 / 回滚落账（真实内存 sqlite，建表复用生产 _onCreate）
  // ─────────────────────────────────────────────────────────────
  group('变更台账 v18（内存库）', () {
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

    Future<ChangeRecord> seed(ChangeRecord r) async {
      await ChangeRecordsDao.upsert(r);
      return r;
    }

    Future<Map<String, Object?>> rawRow(String id) async {
      final rows =
          await db.query('change_records', where: 'id = ?', whereArgs: [id]);
      return rows.single;
    }

    group('record() 新字段落库', () {
      test('来源/目标/退出码/耗时/摘要/diff/初始回滚态都进库，可读回', () async {
        final rec = await ChangeRecordService.record(
          hostId: 'web-01',
          command: 'apt install nginx',
          success: true,
          username: 'deploy',
          source: 'shell',
          targets: [
            '/etc/nginx/nginx.conf',
            'nginx',
            '/etc/nginx/nginx.conf',
          ],
          exitCode: 0,
          durationMs: 1234,
          stdout: 'Reading package lists...\nSetting up nginx',
          stderr: '',
          diffAdditions: 3,
          diffDeletions: 1,
        );

        final got = (await ChangeRecordsDao.getAll())
            .singleWhere((r) => r.id == rec.id);
        expect(got.source, 'shell');
        expect(got.targets, ['/etc/nginx/nginx.conf', 'nginx'],
            reason: 'targets 往返为 List<String> 且已去重');
        expect(got.exitCode, 0);
        expect(got.durationMs, 1234);
        expect(got.outputExcerpt, 'Reading package lists...\nSetting up nginx');
        expect(got.diffAdditions, 3);
        expect(got.diffDeletions, 1);
        expect(got.username, 'deploy');
        expect(got.type, ChangeType.install);
        expect(got.success, isTrue);
        expect(got.rollbackCommand, 'apt remove nginx');
        // 初始回滚态：null / none，不能把"还没回滚过"写成某个结果
        expect(got.rollbackStatus, isNull);
        expect(got.effectiveRollbackStatus, ChangeRollbackStatus.none);
        expect(got.hasRollbackOutcome, isFalse);
        expect(got.rolledBack, isFalse);
        expect(got.rollbackAt, isNull);
        expect(got.rollbackError, isNull);

        // 原始行：确认列真的写进了库，而不只是停留在返回对象上
        final row = await rawRow(rec.id);
        expect(row['source'], 'shell');
        expect(row['targets'], jsonEncode(['/etc/nginx/nginx.conf', 'nginx']));
        expect(row['exitCode'], 0);
        expect(row['durationMs'], 1234);
        expect(row['outputExcerpt'], 'Reading package lists...\nSetting up nginx');
        expect(row['diffAdditions'], 3);
        expect(row['diffDeletions'], 1);
        expect(row['rollbackStatus'], isNull);
        expect(row['rollbackAt'], isNull);
        expect(row['rollbackError'], isNull);
        expect(row['rolledBack'], 0);

        // 全量缓存已移除：record() 落库后必须能从 SQL 读回同一份数据
        final read = await ChangeRecordsDao.getById(rec.id);
        expect(read, isNotNull);
        expect(read!.targets, ['/etc/nginx/nginx.conf', 'nginx']);
        expect(read.source, 'shell');
      });

      test('空白 targets / source 规范化为 null；文件补丁 diff 往返', () async {
        final blank = await ChangeRecordService.record(
          hostId: 'web-01',
          command: 'echo hi > /tmp/a',
          success: true,
          source: '   ',
          targets: ['  ', '', '\t'],
        );
        final blankRow = await rawRow(blank.id);
        expect(blankRow['source'], isNull, reason: '空白来源等同未知，不落空串');
        expect(blankRow['targets'], isNull, reason: '空目标列表不落空数组');
        final blankRead =
            (await ChangeRecordsDao.getAll()).singleWhere((r) => r.id == blank.id);
        expect(blankRead.source, isNull);
        expect(blankRead.targets, isNull);
        expect(blankRead.hasUnknownSource, isTrue);

        final patch = await ChangeRecordService.record(
          hostId: 'web-01',
          command: 'file_patch /etc/nginx/nginx.conf',
          success: true,
          forceType: ChangeType.fileOperation,
          source: 'file_patch',
          targets: ['/etc/nginx/nginx.conf'],
          diffAdditions: 5,
          diffDeletions: 2,
        );
        final patchRead = (await ChangeRecordsDao.getAll())
            .singleWhere((r) => r.id == patch.id);
        expect(patchRead.source, 'file_patch');
        expect(patchRead.type, ChangeType.fileOperation);
        expect(patchRead.rollbackCommand, isNull,
            reason: 'forceType 记录不臆造回滚命令');
        expect(patchRead.diffAdditions, 5);
        expect(patchRead.diffDeletions, 2);
        expect(patchRead.targets, ['/etc/nginx/nginx.conf']);
      });

      test('username 传入时保留，不传且主机不在缓存时为 null', () async {
        final withUser = await ChangeRecordService.record(
          hostId: 'no-such-host-in-cache',
          command: 'echo a > /tmp/a',
          success: true,
          username: 'alice',
        );
        final without = await ChangeRecordService.record(
          hostId: 'no-such-host-in-cache',
          command: 'echo b > /tmp/b',
          success: true,
        );
        final all = await ChangeRecordsDao.getAll();
        expect(all.singleWhere((r) => r.id == withUser.id).username, 'alice');
        expect(all.singleWhere((r) => r.id == without.id).username, isNull);
      });
    });

    group('applyRollbackOutcome / applyOutcomes 回滚结果落账', () {
      ChangeRecord pending(
        String id, {
        String command = 'echo x > /tmp/target',
        String? rollbackCommand = 'rm -f /tmp/target',
      }) =>
          ChangeRecord(
            id: id,
            hostId: 'web-01',
            command: command,
            type: ChangeType.fileOperation,
            rollbackCommand: rollbackCommand,
            timestamp: DateTime(2026, 12, 1, 10),
            success: true,
          );

      test('success：rolledBack=true、状态 success、记录时间、清空 error', () async {
        await seed(pending('s-ok'));
        await ChangeRecordService.applyRollbackOutcome(
            's-ok', ChangeRollbackStatus.success);

        final got = (await ChangeRecordsDao.getById('s-ok'))!;
        expect(got.rollbackStatus, ChangeRollbackStatus.success);
        expect(got.effectiveRollbackStatus, ChangeRollbackStatus.success);
        expect(got.rolledBack, isTrue);
        expect(got.hasRollbackOutcome, isTrue);
        expect(got.rollbackAt, isNotNull);
        expect(got.rollbackError, isNull);

        final row = await rawRow('s-ok');
        expect(row['rollbackStatus'], 'success');
        expect(row['rolledBack'], 1);
        expect(row['rollbackAt'], isA<int>());
        expect(row['rollbackError'], isNull);
      });

      test('markRolledBack 等价于落 success', () async {
        await seed(pending('m-ok'));
        await ChangeRecordService.markRolledBack('m-ok');

        final got = (await ChangeRecordsDao.getById('m-ok'))!;
        expect(got.rollbackStatus, ChangeRollbackStatus.success);
        expect(got.rolledBack, isTrue);
        expect(got.rollbackError, isNull);
        expect(got.rollbackAt, isNotNull);
        expect((await rawRow('m-ok'))['rollbackStatus'], 'success');
      });

      test('failed：rolledBack=false、error 写入且截为 ≤300 字符并保留尾部', () async {
        await seed(pending('f-long'));
        final longError = '${'E' * 400}ERROR_TAIL_MARK';
        await ChangeRecordService.applyRollbackOutcome(
            'f-long', ChangeRollbackStatus.failed,
            error: longError);

        final got = (await ChangeRecordsDao.getById('f-long'))!;
        expect(got.rollbackStatus, ChangeRollbackStatus.failed);
        expect(got.rolledBack, isFalse, reason: '尝试了但失败 ≠ 已撤销');
        expect(got.rollbackAt, isNotNull);
        final err = got.rollbackError;
        expect(err, isNotNull);
        expect(err!.length, ChangeRecordService.maxRollbackErrorChars);
        expect(err.startsWith('…'), isTrue);
        expect(err, '…${longError.substring(longError.length - 299)}');
        expect(err.endsWith('ERROR_TAIL_MARK'), isTrue);

        final row = await rawRow('f-long');
        expect(row['rollbackStatus'], 'failed');
        expect(row['rolledBack'], 0);
        expect((row['rollbackError'] as String).length,
            ChangeRecordService.maxRollbackErrorChars);
      });

      test('failed：error 里的口令脱敏后才落库', () async {
        await seed(pending('f-secret'));
        await ChangeRecordService.applyRollbackOutcome(
            'f-secret', ChangeRollbackStatus.failed,
            error: 'restore failed: password=SuperSecretPw123 (host db-01)');

        final got = (await ChangeRecordsDao.getById('f-secret'))!;
        final err = got.rollbackError;
        expect(err, isNotNull);
        expect(err, isNot(contains('SuperSecretPw123')));
        expect(err, contains('password=***'));
        expect(err, contains('restore failed'));
        expect((await rawRow('f-secret'))['rollbackError'],
            isNot(contains('SuperSecretPw123')));
      });

      test('skipped*/notProcessed：不置 rolledBack 且清空上一次的 rollbackError', () async {
        await seed(pending('k1'));
        await ChangeRecordService.applyRollbackOutcome(
            'k1', ChangeRollbackStatus.failed,
            error: 'boom');
        expect((await ChangeRecordsDao.getById('k1'))!.rollbackError, 'boom');

        for (final status in [
          ChangeRollbackStatus.skippedUserModified,
          ChangeRollbackStatus.skippedIrreversible,
          ChangeRollbackStatus.notProcessed,
        ]) {
          await ChangeRecordService.applyRollbackOutcome('k1', status,
              error: '这次不该留下');
          final got = (await ChangeRecordsDao.getById('k1'))!;
          expect(got.rollbackStatus, status, reason: status.name);
          expect(got.effectiveRollbackStatus, status);
          expect(got.rolledBack, isFalse, reason: '${status.name} 不是回滚成功');
          expect(got.rollbackError, isNull,
              reason: '${status.name} 不该留着旧的失败原因');
          expect(got.rollbackAt, isNotNull);
          expect(got.hasRollbackOutcome, isTrue);
        }

        final row = await rawRow('k1');
        expect(row['rollbackStatus'], 'notProcessed');
        expect(row['rolledBack'], 0);
        expect(row['rollbackError'], isNull);
      });

      test('none 不写账（保持未尝试）', () async {
        await seed(pending('none-1'));
        await ChangeRecordService.applyRollbackOutcome(
            'none-1', ChangeRollbackStatus.none);

        final got = (await ChangeRecordsDao.getById('none-1'))!;
        expect(got.rollbackStatus, isNull);
        expect(got.rollbackAt, isNull);
        expect(got.rolledBack, isFalse);
        final row = await rawRow('none-1');
        expect(row['rollbackStatus'], isNull);
        expect(row['rollbackAt'], isNull);
      });

      test('记录不存在：静默跳过不抛异常，也不碰库', () async {
        await expectLater(
          ChangeRecordService.applyRollbackOutcome(
              'ghost-id', ChangeRollbackStatus.success),
          completes,
        );
        await expectLater(
          ChangeRecordService.applyRollbackOutcome(
              'ghost-id', ChangeRollbackStatus.failed,
              error: 'x'),
          completes,
        );
        final rows = await db.query('change_records',
            where: 'id = ?', whereArgs: ['ghost-id']);
        expect(rows, isEmpty);
      });

      test('写库抛异常：异常向上抛，库里记录保持原值（不留下"已撤销"）', () async {
        await seed(pending('w-fail'));
        final failing = _ThrowingDatabase(db);
        ChangeRecordsDao.databaseOverride = failing;
        await expectLater(
          ChangeRecordService.applyRollbackOutcome(
              'w-fail', ChangeRollbackStatus.success),
          throwsA(isA<StateError>()),
        );
        expect(failing.insertAttempts, 1,
            reason: '确实尝试了写库，且失败异常向上抛给调用方');

        ChangeRecordsDao.databaseOverride = db;
        final got = (await ChangeRecordsDao.getById('w-fail'))!;
        expect(got.rollbackStatus, isNull,
            reason: '写库失败必须整笔回滚：重启后从库里读不能变成"已回滚"');
        expect(got.rolledBack, isFalse);
        expect(got.rollbackAt, isNull);
        expect(got.rollbackError, isNull);
        final row = await rawRow('w-fail');
        expect(row['rollbackStatus'], isNull);
        expect(row['rolledBack'], 0);
        expect(row['rollbackAt'], isNull);
      });

      test('写库抛异常：已有 failed 结果时库里原值完整保留（不被 success 覆盖）',
          () async {
        await seed(pending('w-fail2'));
        await ChangeRecordService.applyRollbackOutcome(
            'w-fail2', ChangeRollbackStatus.failed,
            error: '原始的失败原因');
        final before = (await ChangeRecordsDao.getById('w-fail2'))!;
        final prevAt = before.rollbackAt;
        expect(before.rollbackStatus, ChangeRollbackStatus.failed);
        expect(prevAt, isNotNull);

        final failing = _ThrowingDatabase(db);
        ChangeRecordsDao.databaseOverride = failing;
        await expectLater(
          ChangeRecordService.applyRollbackOutcome(
              'w-fail2', ChangeRollbackStatus.success),
          throwsA(isA<StateError>()),
        );
        expect(failing.insertAttempts, 1);

        ChangeRecordsDao.databaseOverride = db;
        final got = (await ChangeRecordsDao.getById('w-fail2'))!;
        expect(got.rollbackStatus, ChangeRollbackStatus.failed);
        expect(got.rolledBack, isFalse);
        expect(got.rollbackError, '原始的失败原因');
        expect(got.rollbackAt, prevAt, reason: '原回滚时间也不能被写失败污染');
      });

      test('applyOutcomes：逐条落账，多种结果各归各位', () async {
        for (final id in ['o-ok', 'o-fail', 'o-mod', 'o-nt', 'o-none']) {
          await seed(pending(id));
        }
        await ChangeRecordService.applyOutcomes(const [
          RollbackOutcome(recordId: 'o-ok', status: ChangeRollbackStatus.success),
          RollbackOutcome(
              recordId: 'o-fail',
              status: ChangeRollbackStatus.failed,
              error: 'permission denied'),
          RollbackOutcome(
              recordId: 'o-mod',
              status: ChangeRollbackStatus.skippedUserModified),
          RollbackOutcome(
              recordId: 'o-nt', status: ChangeRollbackStatus.notProcessed),
          RollbackOutcome(recordId: 'o-none', status: ChangeRollbackStatus.none),
        ]);

        final ok = (await ChangeRecordsDao.getById('o-ok'))!;
        expect(ok.rollbackStatus, ChangeRollbackStatus.success);
        expect(ok.rolledBack, isTrue);

        final fail = (await ChangeRecordsDao.getById('o-fail'))!;
        expect(fail.rollbackStatus, ChangeRollbackStatus.failed);
        expect(fail.rollbackError, 'permission denied');
        expect(fail.rolledBack, isFalse);

        final mod = (await ChangeRecordsDao.getById('o-mod'))!;
        expect(mod.rollbackStatus, ChangeRollbackStatus.skippedUserModified);
        expect(mod.rollbackError, isNull);
        expect(mod.rolledBack, isFalse);

        final nt = (await ChangeRecordsDao.getById('o-nt'))!;
        expect(nt.rollbackStatus, ChangeRollbackStatus.notProcessed);
        expect(nt.rolledBack, isFalse);

        final none = (await ChangeRecordsDao.getById('o-none'))!;
        expect(none.rollbackStatus, isNull);
        expect(none.rollbackAt, isNull);

        expect((await rawRow('o-ok'))['rollbackStatus'], 'success');
        expect((await rawRow('o-ok'))['rolledBack'], 1);
        expect((await rawRow('o-fail'))['rollbackStatus'], 'failed');
        expect((await rawRow('o-fail'))['rollbackError'], 'permission denied');
        expect((await rawRow('o-mod'))['rollbackStatus'], 'skippedUserModified');
        expect((await rawRow('o-nt'))['rollbackStatus'], 'notProcessed');
        expect((await rawRow('o-none'))['rollbackStatus'], isNull);
      });

      test('applyOutcomes：单条写库失败被隔离，不影响其余记录', () async {
        for (final id in ['iso-1', 'iso-bad', 'iso-3']) {
          await seed(pending(id));
        }
        final failing = _FailOnIdDatabase(db, 'iso-bad');
        ChangeRecordsDao.databaseOverride = failing;

        await ChangeRecordService.applyOutcomes(const [
          RollbackOutcome(recordId: 'iso-1', status: ChangeRollbackStatus.success),
          RollbackOutcome(
              recordId: 'iso-bad', status: ChangeRollbackStatus.success),
          RollbackOutcome(
              recordId: 'iso-3',
              status: ChangeRollbackStatus.failed,
              error: 'later failed'),
        ]);

        expect(failing.failedAttempts, 1);
        expect((await ChangeRecordsDao.getById('iso-1'))!.rollbackStatus,
            ChangeRollbackStatus.success);
        final bad = (await ChangeRecordsDao.getById('iso-bad'))!;
        expect(bad.rollbackStatus, isNull,
            reason: '写库失败的记录库里保持原态（仍是未尝试），不能留下半写的成功态');
        expect(bad.rolledBack, isFalse);
        expect(bad.rollbackAt, isNull);
        expect((await ChangeRecordsDao.getById('iso-3'))!.rollbackStatus,
            ChangeRollbackStatus.failed);
        expect((await ChangeRecordsDao.getById('iso-3'))!.rollbackError,
            'later failed');

        expect((await rawRow('iso-1'))['rollbackStatus'], 'success');
        expect((await rawRow('iso-3'))['rollbackStatus'], 'failed');
        expect((await rawRow('iso-bad'))['rollbackStatus'], isNull);
      });

      test('applyOutcomes：已 success 的记录跳过重复写，写库坏着也不报错', () async {
        final already = ChangeRecord(
          id: 'dup-ok',
          hostId: 'web-01',
          command: 'echo x > /tmp/t',
          type: ChangeType.fileOperation,
          rollbackStatus: ChangeRollbackStatus.success,
          rollbackAt: DateTime(2026, 12, 1, 10, 5),
          timestamp: DateTime(2026, 12, 1),
          success: true,
        );
        await seed(already);
        final prevAt = (await ChangeRecordsDao.getById('dup-ok'))!.rollbackAt;
        expect(prevAt, DateTime(2026, 12, 1, 10, 5));

        // 读路径（getById）委托真实库，写路径必失败 —— 只要触发了写就会抛/计数
        final failing = _ThrowingDatabase(db);
        ChangeRecordsDao.databaseOverride = failing;
        await ChangeRecordService.applyOutcomes(const [
          RollbackOutcome(recordId: 'dup-ok', status: ChangeRollbackStatus.success),
          RollbackOutcome(recordId: 'ghost', status: ChangeRollbackStatus.success),
        ]);

        expect(failing.insertAttempts, 0,
            reason: '已 success 的不应再写一次（executeRollback 内已落过账）');
        ChangeRecordsDao.databaseOverride = db;
        final after = (await ChangeRecordsDao.getById('dup-ok'))!;
        expect(after.rollbackAt, prevAt, reason: '跳过写账不能刷新原回滚时间');
        expect(after.rollbackStatus, ChangeRollbackStatus.success);
      });
    });

    group('query / hostSummaries 台账搜索、筛选与分页（SQL）', () {
      final base = DateTime(2026, 12, 1, 10);

      Future<void> seedAll() async {
        await ChangeRecordsDao.upsert(ChangeRecord(
          id: 's1',
          hostId: 'web-01',
          command: 'sudo apt install nginx',
          type: ChangeType.install,
          rollbackCommand: 'sudo apt remove nginx',
          timestamp: base.add(const Duration(minutes: 1)),
          success: true,
        ));
        await ChangeRecordsDao.upsert(ChangeRecord(
          id: 's2',
          hostId: 'web-01',
          command: 'systemctl start app',
          type: ChangeType.startService,
          rollbackCommand: 'systemctl stop app',
          rollbackStatus: ChangeRollbackStatus.success,
          timestamp: base.add(const Duration(minutes: 2)),
          success: true,
        ));
        await ChangeRecordsDao.upsert(ChangeRecord(
          id: 's3',
          hostId: 'db-01',
          command: 'file_patch /etc/my.cnf',
          type: ChangeType.fileOperation,
          source: 'file_patch',
          targets: ['/etc/my.cnf', '/etc/my.extra'],
          rollbackCommand: 'cp /var/backups/my.cnf /etc/my.cnf',
          rollbackStatus: ChangeRollbackStatus.failed,
          rollbackError: 'disk full',
          timestamp: base.add(const Duration(minutes: 3)),
          success: true,
        ));
        await ChangeRecordsDao.upsert(ChangeRecord(
          id: 's4',
          hostId: 'db-01',
          command: 'rm -f /tmp/cache.dat',
          type: ChangeType.fileOperation,
          targets: ['/tmp/cache.dat'],
          rollbackCommand: 'cp /var/backups/cache.dat /tmp/cache.dat',
          rollbackStatus: ChangeRollbackStatus.notProcessed,
          timestamp: base.add(const Duration(minutes: 4)),
          success: true,
        ));
        await ChangeRecordsDao.upsert(ChangeRecord(
          id: 's5',
          hostId: 'web-02',
          command: 'chmod 600 /etc/secret.conf',
          type: ChangeType.permission,
          rollbackStatus: ChangeRollbackStatus.skippedIrreversible,
          timestamp: base.add(const Duration(minutes: 5)),
          success: true,
        ));
        await ChangeRecordsDao.upsert(ChangeRecord(
          id: 's6',
          hostId: 'web-01',
          command: 'yum install Redis',
          type: ChangeType.install,
          rollbackCommand: 'yum remove Redis',
          timestamp: base.add(const Duration(minutes: 6)),
          success: true,
        ));
      }

      List<String> idsOf(List<ChangeRecord> list) =>
          list.map((r) => r.id).toList();

      /// 查一页并把记录 id 取出来（多数断言只关心命中集合与顺序）
      Future<List<String>> idsOfQuery({
        String? hostId,
        ChangeType? type,
        bool onlyRollbackable = false,
        bool onlyRollbackFailed = false,
        String keyword = '',
        Map<String, String> hostNames = const {},
        String? Function(ChangeType)? typeLabelOf,
        int limit = 100,
        int offset = 0,
      }) async =>
          idsOf((await ChangeRecordService.query(
            hostId: hostId,
            type: type,
            onlyRollbackable: onlyRollbackable,
            onlyRollbackFailed: onlyRollbackFailed,
            keyword: keyword,
            hostNames: hostNames,
            typeLabelOf: typeLabelOf,
            limit: limit,
            offset: offset,
          ))
              .records);

      test('无条件返回全部记录，按时间倒序，total 为总数', () async {
        await seedAll();
        final page = await ChangeRecordService.query();
        expect(idsOf(page.records), ['s6', 's5', 's4', 's3', 's2', 's1']);
        expect(page.total, 6);
      });

      test('按 hostId 筛选', () async {
        await seedAll();
        expect(await idsOfQuery(hostId: 'web-01'), ['s6', 's2', 's1']);
        expect(await idsOfQuery(hostId: 'db-01'), ['s4', 's3']);
        final ghost = await ChangeRecordService.query(hostId: 'ghost-host');
        expect(ghost.records, isEmpty);
        expect(ghost.total, 0);
      });

      test('按 type 筛选', () async {
        await seedAll();
        expect(await idsOfQuery(type: ChangeType.install), ['s6', 's1']);
        expect(await idsOfQuery(type: ChangeType.fileOperation), ['s4', 's3']);
        expect(await idsOfQuery(type: ChangeType.permission), ['s5']);
        final none = await ChangeRecordService.query(type: ChangeType.uninstall);
        expect(none.records, isEmpty);
        expect(none.total, 0);
      });

      test('onlyRollbackable：排除已 success 与不可回滚的，failed/skipped*/notProcessed 仍留在列表', () async {
        await seedAll();
        // s2 已 success → 排除；s5 没有回滚方式 → 排除；
        // s3(failed)/s4(notProcessed) 仍可重试 → 保留
        expect(await idsOfQuery(onlyRollbackable: true),
            ['s6', 's4', 's3', 's1']);
        final web01 = await ChangeRecordService.query(
            hostId: 'web-01', onlyRollbackable: true);
        expect(idsOf(web01.records), ['s6', 's1']);
        expect(web01.total, 2);
      });

      test('onlyRollbackFailed 只保留 failed 的记录', () async {
        await seedAll();
        final page = await ChangeRecordService.query(onlyRollbackFailed: true);
        expect(idsOf(page.records), ['s3']);
        expect(page.total, 1);
        final web01 = await ChangeRecordService.query(
            hostId: 'web-01', onlyRollbackFailed: true);
        expect(web01.records, isEmpty,
            reason: '失败筛选不能把别的未失败记录混进来');
        expect(web01.total, 0);
        expect(await idsOfQuery(hostId: 'db-01', onlyRollbackFailed: true),
            ['s3']);
      });

      test('keyword：大小写不敏感，命中 command / targets / hostId / hostNames / 类型', () async {
        await seedAll();
        expect(await idsOfQuery(keyword: 'REDIS'), ['s6'],
            reason: '命中 command，大小写不敏感');
        expect(await idsOfQuery(keyword: 'MY.EXTRA'), ['s3'],
            reason: '命中 targets');
        expect(await idsOfQuery(keyword: 'DB-01'), ['s4', 's3'],
            reason: '命中 hostId');
        expect(await idsOfQuery(keyword: '   '),
            ['s6', 's5', 's4', 's3', 's2', 's1'],
            reason: '空白关键字等于不过滤');
        expect(await idsOfQuery(keyword: 'restartservice'), [],
            reason: '没有该类型时不误命中');
        expect(await idsOfQuery(keyword: 'StartService'), ['s2'],
            reason: '命中类型枚举名，大小写不敏感');
        expect(
          await idsOfQuery(
              keyword: 'gateway', hostNames: const {'web-02': '生产网关 Gateway'}),
          ['s5'],
          reason: '命中调用方提供的 hostName',
        );
        expect(await idsOfQuery(keyword: 'gateway'), [],
            reason: '没有 hostNames 时不凭空匹配');

        String label(ChangeType t) => switch (t) {
              ChangeType.install => '安装软件',
              ChangeType.permission => '权限变更',
              _ => '文件改动',
            };
        expect(
          await idsOfQuery(keyword: '权限变更', typeLabelOf: label),
          ['s5'],
          reason: '命中本地化类型文案',
        );
        expect(
          await idsOfQuery(keyword: '安装软件', typeLabelOf: label),
          ['s6', 's1'],
        );
        expect(await idsOfQuery(keyword: '安装软件'), [],
            reason: '未提供 typeLabelOf 时不能凭空匹配类型文案');
        expect(
          await idsOfQuery(keyword: 'my.cnf', type: ChangeType.fileOperation),
          ['s3'],
        );
      });

      test('keyword：LIKE 通配符 % _ \\ 按字面量匹配（不误命中别的记录）', () async {
        final ts = base.add(const Duration(minutes: 1));
        Future<void> put(String id, String command) =>
            ChangeRecordsDao.upsert(ChangeRecord(
              id: id,
              hostId: 'esc-host',
              command: command,
              type: ChangeType.other,
              timestamp: ts,
              success: true,
            ));
        await put('e-pct', 'echo 100% > /tmp/a');
        await put('e-100x', 'echo 100x > /tmp/a'); // 若 % 当通配符会误命中
        await put('e-us', 'echo foo_bar > /tmp/b');
        await put('e-plain', 'echo fooxbar > /tmp/d'); // 若 _ 当通配符会误命中
        await put('e-bs', r'echo a\b > /tmp/c');
        await put('e-ab', 'echo ab > /tmp/f'); // 若 \ 未转义会误命中

        expect(await idsOfQuery(keyword: '100%'), ['e-pct']);
        expect(await idsOfQuery(keyword: '%'), ['e-pct'],
            reason: '单独的 % 必须当字面量，不能匹配全表');
        expect(await idsOfQuery(keyword: 'foo_bar'), ['e-us']);
        expect(await idsOfQuery(keyword: '_'), ['e-us'],
            reason: '单独的 _ 必须当字面量，不能匹配任意单字符');
        expect(await idsOfQuery(keyword: r'a\b'), ['e-bs']);
      });

      test('hostNames / typeLabelOf 换算为维度集合后与关键字 OR，未命中时不会扩大结果', () async {
        await seedAll();
        // 关键字命中 command（s6） OR hostName 命中 db-01（s4/s3）
        final union = await ChangeRecordService.query(
          keyword: 'redis',
          hostNames: const {'db-01': 'Redis 主库'},
        );
        expect(idsOf(union.records), ['s6', 's4', 's3']);
        expect(union.total, 3);

        // 关键字命中 s6；hostNames 里的 Gateway 匹配不到 redis → 只命中 s6
        final both = await ChangeRecordService.query(
          keyword: 'redis',
          hostNames: const {'web-02': '生产网关 Gateway'},
        );
        expect(idsOf(both.records), ['s6']);
        expect(both.total, 1);

        // 关键字为 gateway、hostNames 命中 web-02 → 只带出该主机（s5）
        final byName = await ChangeRecordService.query(
          keyword: 'gateway',
          hostNames: const {'web-02': '生产网关 Gateway'},
        );
        expect(idsOf(byName.records), ['s5']);
        expect(byName.total, 1,
            reason: 'hostName 维度只带来对应主机，不会把别的记录带进来');
      });

      test('hostSummaries：按主机聚合、筛选透传（hostNames 换算 / typeLabelOf 换算）', () async {
        await seedAll();
        final all = await ChangeRecordService.hostSummaries();
        expect(all.map((s) => s.hostId).toList(), ['web-01', 'web-02', 'db-01']);
        final web01 = all.singleWhere((s) => s.hostId == 'web-01');
        expect(web01.total, 3);
        expect(web01.lastTimestamp, base.add(const Duration(minutes: 6)));
        expect(web01.rollbackFailed, 0);
        expect(web01.rollbackable, 2, reason: 's2 已 success，只有 s6/s1 可回滚');
        final db01 = all.singleWhere((s) => s.hostId == 'db-01');
        expect(db01.total, 2);
        expect(db01.lastTimestamp, base.add(const Duration(minutes: 4)));
        expect(db01.rollbackFailed, 1);
        expect(db01.rollbackable, 2);
        final web02 = all.singleWhere((s) => s.hostId == 'web-02');
        expect(web02.total, 1);
        expect(web02.rollbackFailed, 0);
        expect(web02.rollbackable, 0, reason: 's5 是 skippedIrreversible 且无回滚命令');

        // hostNames 命中 web-02
        final byName = await ChangeRecordService.hostSummaries(
          keyword: 'gateway',
          hostNames: const {'web-02': '生产网关 Gateway'},
        );
        expect(byName.map((s) => s.hostId).toList(), ['web-02']);
        expect(byName.single.total, 1);

        // typeLabelOf 命中"安装软件" → web-01 的 s1/s6
        String label(ChangeType t) => switch (t) {
              ChangeType.install => '安装软件',
              ChangeType.permission => '权限变更',
              _ => '文件改动',
            };
        final byLabel = await ChangeRecordService.hostSummaries(
          keyword: '安装软件',
          typeLabelOf: label,
        );
        expect(byLabel.map((s) => s.hostId).toList(), ['web-01']);
        expect(byLabel.single.total, 2);
        expect(byLabel.single.lastTimestamp, base.add(const Duration(minutes: 6)));
        expect(
          (await ChangeRecordService.hostSummaries(keyword: '安装软件')).isEmpty,
          isTrue,
          reason: '未提供 typeLabelOf 时不能凭空匹配类型文案',
        );

        // onlyRollbackable / onlyRollbackFailed 与 query 同口径透传
        final rb =
            await ChangeRecordService.hostSummaries(onlyRollbackable: true);
        expect(rb.map((s) => s.hostId).toList(), ['web-01', 'db-01']);
        expect(rb.map((s) => s.total).toList(), [2, 2]);
        final failed =
            await ChangeRecordService.hostSummaries(onlyRollbackFailed: true);
        expect(failed.map((s) => s.hostId).toList(), ['db-01']);
        expect(failed.single.total, 1);
      });

      test('多条件组合取交集', () async {
        await seedAll();
        expect(await idsOfQuery(hostId: 'web-01', onlyRollbackable: true),
            ['s6', 's1']);
        expect(
          await idsOfQuery(
              hostId: 'db-01',
              type: ChangeType.fileOperation,
              onlyRollbackFailed: true),
          ['s3'],
        );
        expect(
          await idsOfQuery(
              hostId: 'web-01', keyword: 'redis', onlyRollbackable: true),
          ['s6'],
        );
        expect(
            await idsOfQuery(hostId: 'web-01', onlyRollbackFailed: true), []);
        expect(await idsOfQuery(keyword: 'redis', type: ChangeType.permission),
            []);
      });

      test('超过 200 条：limit 足够时全部返回；默认页 100 条且 total/offset 可翻全', () async {
        final start = DateTime(2026, 1, 1);
        // 直接批量插库：205 条逐条 upsert 太慢，且这里只关心查询/分页本身
        final batch = db.batch();
        for (var i = 0; i < 205; i++) {
          batch.insert('change_records', {
            'id': 'bulk-$i',
            'hostId': 'bulk-host',
            'command': 'bulkcmd echo $i',
            'type': 'fileOperation',
            'timestamp': start.add(Duration(minutes: i)).millisecondsSinceEpoch,
            'success': 1,
            'rolledBack': 0,
          });
        }
        await batch.commit(noResult: true);

        // limit 足够大：205 条全部返回（不会在 200 处静默截断）
        final all = await ChangeRecordService.query(limit: 300);
        expect(all.records, hasLength(205));
        expect(all.total, 205);
        expect(all.records.first.id, 'bulk-204',
            reason: '按时间倒序，最新的在最前');
        expect(all.records.last.id, 'bulk-0');

        final filtered = await ChangeRecordService.query(
            keyword: 'BULKCMD', hostId: 'bulk-host', limit: 300);
        expect(filtered.records, hasLength(205),
            reason: '搜索/筛选同样不截断');
        expect(filtered.total, 205);

        // 默认分页：limit=100，total 仍为过滤后的 205
        final page1 = await ChangeRecordService.query();
        expect(page1.records, hasLength(100));
        expect(page1.total, 205);
        expect(page1.records.first.id, 'bulk-204');
        expect(page1.records.last.id, 'bulk-105');

        final page2 =
            await ChangeRecordService.query(limit: 100, offset: 100);
        expect(page2.records, hasLength(100));
        expect(page2.total, 205);
        expect(page2.records.first.id, 'bulk-104');
        expect(page2.records.last.id, 'bulk-5');

        final page3 =
            await ChangeRecordService.query(limit: 100, offset: 200);
        expect(page3.records, hasLength(5));
        expect(page3.total, 205);
        expect(idsOf(page3.records),
            ['bulk-4', 'bulk-3', 'bulk-2', 'bulk-1', 'bulk-0']);

        // 三页拼起来不重不漏，完整覆盖倒序全集
        final merged = [
          ...idsOf(page1.records),
          ...idsOf(page2.records),
          ...idsOf(page3.records),
        ];
        expect(merged, List.generate(205, (i) => 'bulk-${204 - i}'));

        // offset 越界：空 records 但 total 正确
        final beyond =
            await ChangeRecordService.query(limit: 100, offset: 205);
        expect(beyond.records, isEmpty);
        expect(beyond.total, 205);
      });
    });

    group('executeRollback 落账', () {
      ChangeRecord rb(
        String id, {
        String command = 'echo x > /tmp/nginx.conf',
        ChangeType type = ChangeType.fileOperation,
        String? rollbackCommand = 'rm -f /tmp/nginx.conf',
        String? localRestoreFrom,
        String? localRestoreTo,
      }) =>
          ChangeRecord(
            id: id,
            hostId: 'web-01',
            command: command,
            type: type,
            rollbackCommand: rollbackCommand,
            localRestoreFrom: localRestoreFrom,
            localRestoreTo: localRestoreTo,
            timestamp: DateTime(2026, 12, 1),
            success: true,
          );

      test('远端回滚成功：success 落账，rolledBack=true', () async {
        final ex = _StubExecutor();
        final record = await seed(rb('rb-ok',
            command: 'sudo apt install nginx',
            type: ChangeType.install,
            rollbackCommand: 'sudo apt remove nginx'));

        final result = await ChangeRecordService.executeRollback(record, ex);

        expect(result, isNotNull);
        expect(result!.success, isTrue);
        expect(ex.lastCommand, 'sudo apt remove nginx');
        final got = (await ChangeRecordsDao.getById('rb-ok'))!;
        expect(got.rollbackStatus, ChangeRollbackStatus.success);
        expect(got.rolledBack, isTrue);
        expect(got.rollbackAt, isNotNull);
        expect(got.rollbackError, isNull);
        final row = await rawRow('rb-ok');
        expect(row['rollbackStatus'], 'success');
        expect(row['rolledBack'], 1);
        expect(row['rollbackAt'], isA<int>());
      });

      test('远端回滚失败（stderr 非空）：failed 落账，error=stderr，rolledBack=false',
          () async {
        final ex = _StubExecutor(
          result: CommandResult(
            stdout: '',
            stderr: 'nginx: unit not found\n',
            exitCode: 5,
            duration: Duration.zero,
          ),
        );
        final record = await seed(rb('rb-fail',
            command: 'sudo systemctl start nginx',
            type: ChangeType.startService,
            rollbackCommand: 'sudo systemctl stop nginx'));

        final result = await ChangeRecordService.executeRollback(record, ex);

        expect(result, isNotNull);
        expect(result!.success, isFalse);
        final got = (await ChangeRecordsDao.getById('rb-fail'))!;
        expect(got.rollbackStatus, ChangeRollbackStatus.failed);
        expect(got.rolledBack, isFalse);
        expect(got.rollbackAt, isNotNull);
        expect(got.rollbackError, 'nginx: unit not found',
            reason: '失败原因取 stderr（去首尾空白）');
        final row = await rawRow('rb-fail');
        expect(row['rollbackStatus'], 'failed');
        expect(row['rolledBack'], 0);
        expect(row['rollbackError'], 'nginx: unit not found');
      });

      test('远端失败且 stderr 空白：error 回落为"退出码 N"', () async {
        final ex = _StubExecutor(
          result: CommandResult(
            stdout: '',
            stderr: '  \n',
            exitCode: 127,
            duration: Duration.zero,
          ),
        );
        final record = await seed(rb('rb-exit'));

        final result = await ChangeRecordService.executeRollback(record, ex);

        expect(result!.success, isFalse);
        final got = (await ChangeRecordsDao.getById('rb-exit'))!;
        expect(got.rollbackStatus, ChangeRollbackStatus.failed);
        expect(got.rollbackError, '退出码 127');
        expect(got.rolledBack, isFalse);
      });

      test('远端失败原因里的口令脱敏后才落账', () async {
        final ex = _StubExecutor(
          result: CommandResult(
            stdout: '',
            stderr: 'restore failed: password=TopSecretPw#1',
            exitCode: 1,
            duration: Duration.zero,
          ),
        );
        final record = await seed(rb('rb-secret'));

        await ChangeRecordService.executeRollback(record, ex);

        final got = (await ChangeRecordsDao.getById('rb-secret'))!;
        expect(got.rollbackStatus, ChangeRollbackStatus.failed);
        expect(got.rollbackError, isNotNull);
        expect(got.rollbackError, isNot(contains('TopSecretPw#1')));
        expect(got.rollbackError, contains('password=***'));
        expect((await rawRow('rb-secret'))['rollbackError'],
            isNot(contains('TopSecretPw#1')));
      });

      test('blocked 回滚命令：不交给执行器，直接 failed 落账并返回失败结果', () async {
        final ex = _StubExecutor();
        final record = await seed(rb('rb-blocked',
            command: 'rm -rf /tmp/build', rollbackCommand: 'rm -rf /'));

        final result = await ChangeRecordService.executeRollback(record, ex);

        expect(result, isNotNull);
        expect(result!.success, isFalse);
        expect(result.exitCode, -1);
        expect(result.stderr, contains('回滚命令被安全系统拦截'));
        expect(ex.calls, 0, reason: '被拦截的回滚命令绝不能真的执行');
        final got = (await ChangeRecordsDao.getById('rb-blocked'))!;
        expect(got.rollbackStatus, ChangeRollbackStatus.failed);
        expect(got.rolledBack, isFalse);
        expect(got.rollbackAt, isNotNull);
        expect(got.rollbackError, contains('回滚命令被安全系统拦截'));
        expect((await rawRow('rb-blocked'))['rollbackStatus'], 'failed');
      });

      test('执行器抛异常：异常向上抛，但已先落 failed', () async {
        final ex = _StubExecutor(throwError: StateError('连接已断开'));
        final record = await seed(rb('rb-throw'));

        await expectLater(
          ChangeRecordService.executeRollback(record, ex),
          throwsA(isA<StateError>()),
        );

        expect(ex.calls, 1);
        final got = (await ChangeRecordsDao.getById('rb-throw'))!;
        expect(got.rollbackStatus, ChangeRollbackStatus.failed);
        expect(got.rolledBack, isFalse);
        expect(got.rollbackAt, isNotNull);
        expect(got.rollbackError, contains('连接已断开'));
        expect((await rawRow('rb-throw'))['rollbackStatus'], 'failed');
      });

      test('未连接或 executor 为 null：返回 null 且不改台账状态', () async {
        final record = await seed(rb('rb-null'));

        expect(await ChangeRecordService.executeRollback(record, null), isNull);
        final disconnected = _StubExecutor(connected: false);
        expect(
            await ChangeRecordService.executeRollback(record, disconnected),
            isNull);
        expect(disconnected.calls, 0);

        final got = (await ChangeRecordsDao.getById('rb-null'))!;
        expect(got.rollbackStatus, isNull,
            reason: '未真正尝试回滚不能写成 failed');
        expect(got.rollbackAt, isNull);
        expect(got.rolledBack, isFalse);
        final row = await rawRow('rb-null');
        expect(row['rollbackStatus'], isNull);
        expect(row['rollbackAt'], isNull);
      });

      test('本机还原副本不存在：failed 落账并返回失败', () async {
        final sandbox = await Directory.systemTemp.createTemp('ai_ledger_restore_');
        addTearDown(() async {
          try {
            await sandbox.delete(recursive: true);
          } catch (_) {}
        });
        final target = '${sandbox.path}/cfg/app.conf';
        final record = await seed(rb('rb-local-missing',
            command: 'local_file_delete $target',
            rollbackCommand: null,
            localRestoreFrom: '${sandbox.path}/gone.bak',
            localRestoreTo: target));

        final result = await ChangeRecordService.executeRollback(record, null);

        expect(result, isNotNull);
        expect(result!.success, isFalse);
        expect(result.stderr, contains('副本已不存在'));
        final got = (await ChangeRecordsDao.getById('rb-local-missing'))!;
        expect(got.rollbackStatus, ChangeRollbackStatus.failed);
        expect(got.rolledBack, isFalse);
        expect(got.rollbackAt, isNotNull);
        expect(got.rollbackError, contains('副本已不存在'));
        expect((await rawRow('rb-local-missing'))['rollbackStatus'], 'failed');
      });

      test('本机还原成功：success 落账，rolledBack=true', () async {
        final sandbox = await Directory.systemTemp.createTemp('ai_ledger_restore_');
        addTearDown(() async {
          try {
            await sandbox.delete(recursive: true);
          } catch (_) {}
        });
        final copy = File('${sandbox.path}/bak_file')
          ..writeAsStringSync('original');
        final target = '${sandbox.path}/restored/cfg.conf';
        final record = await seed(rb('rb-local-ok',
            command: 'local_file_delete $target',
            rollbackCommand: null,
            localRestoreFrom: copy.path,
            localRestoreTo: target));

        final result = await ChangeRecordService.executeRollback(record, null);

        expect(result, isNotNull);
        expect(result!.success, isTrue, reason: result.stderr);
        expect(File(target).readAsStringSync(), 'original');
        final got = (await ChangeRecordsDao.getById('rb-local-ok'))!;
        expect(got.rollbackStatus, ChangeRollbackStatus.success);
        expect(got.rolledBack, isTrue);
        expect(got.rollbackAt, isNotNull);
        expect(got.rollbackError, isNull);
        final row = await rawRow('rb-local-ok');
        expect(row['rollbackStatus'], 'success');
        expect(row['rolledBack'], 1);
      });

      test('回滚已成功但写账失败：仍返回成功结果，库里不留下假账', () async {
        final record = await seed(rb('rb-wfail'));
        final failing = _ThrowingDatabase(db);
        ChangeRecordsDao.databaseOverride = failing;

        final result =
            await ChangeRecordService.executeRollback(record, _StubExecutor());

        expect(result, isNotNull);
        expect(result!.success, isTrue,
            reason: '台账写失败不能把已成功的回滚报成失败');
        expect(failing.insertAttempts, 1, reason: '确实尝试落账但写库失败');

        ChangeRecordsDao.databaseOverride = db;
        final got = (await ChangeRecordsDao.getById('rb-wfail'))!;
        expect(got.rollbackStatus, isNull,
            reason: '写账失败后库里保持未尝试，不能显示成已落账');
        expect(got.rolledBack, isFalse);
        expect(got.rollbackAt, isNull);
      });
    });
  });
}
