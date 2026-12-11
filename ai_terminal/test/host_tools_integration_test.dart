import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:ai_terminal/core/db_init.dart';
import 'package:ai_terminal/models/change_record.dart';
import 'package:ai_terminal/models/host_config.dart';
import 'package:ai_terminal/models/host_draft.dart';
import 'package:ai_terminal/models/host_memory.dart';
import 'package:ai_terminal/models/runbook.dart';
import 'package:ai_terminal/models/runbook_draft.dart';
import 'package:ai_terminal/services/change_window_service.dart';
import 'package:ai_terminal/services/command_executor.dart';
import 'package:ai_terminal/services/daos.dart';
import 'package:ai_terminal/services/host_draft_tools.dart';
import 'package:ai_terminal/services/host_memory_extractor.dart';
import 'package:ai_terminal/services/host_memory_injection.dart';
import 'package:ai_terminal/services/host_memory_rules.dart';
import 'package:ai_terminal/utils/audit_logger.dart';
import 'package:ai_terminal/services/workflow_tools.dart';
import 'package:ai_terminal/utils/tool_args_parser.dart';

/// 可编排的 fake executor：记录收到的命令，并按脚本返回退出码。
///
/// 工作流工具会真的调用 executeAndWait，因此不能只给空实现 —— 断言
/// "被拒的命令不会下发" 必须能看到 executor 到底收到了什么。
class _ScriptedExecutor implements CommandExecutor {
  final List<String> commands = [];

  @override
  bool get isConnected => true;
  @override
  Stream<String> get output => const Stream.empty();
  @override
  void execute(String command) => commands.add(command);
  @override
  Future<CommandResult> executeAndWait(
    String command, {
    Duration timeout = const Duration(seconds: 60),
    Completer<void>? cancelToken,
    String? sudoPassword,
    Future<String?> Function(String prompt)? onInteractivePrompt,
  }) async {
    commands.add(command);
    return CommandResult(
        stdout: 'ok',
        stderr: '',
        exitCode: 0,
        duration: const Duration(milliseconds: 5));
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
          stdout: '', stderr: 'mock', exitCode: -1, duration: Duration.zero);
  @override
  void writeToTerminal(String data) {}
}

/// 执行即抛异常的执行器：模拟取消、连接断开这类"命令没有正常返回"的路径。
class _ThrowingExecutor extends _ScriptedExecutor {
  @override
  Future<CommandResult> executeAndWait(
    String command, {
    Duration timeout = const Duration(seconds: 60),
    Completer<void>? cancelToken,
    String? sudoPassword,
    Future<String?> Function(String prompt)? onInteractivePrompt,
  }) async {
    commands.add(command);
    throw StateError('连接已断开');
  }
}

void _applyOverrides(Database? db) {
  HostsDao.databaseOverride = db;
  HostMemoriesDao.databaseOverride = db;
  HostDraftsDao.databaseOverride = db;
  RunbookDraftsDao.databaseOverride = db;
  RunbooksDao.databaseOverride = db;
  RunbookSchedulesDao.databaseOverride = db;
  RunbookRunsDao.databaseOverride = db;
  ChangeRecordsDao.databaseOverride = db;
  AuditLogsDao.databaseOverride = db;
}

/// 把生产 schema 整个建到内存库。
///
/// 不在测试里手抄 DDL：建表只有一份事实来源（DbInit._onCreate），手抄的那份
/// 一旦与生产漂移，测试就会在错误的表结构上变绿。
///
/// 建完立刻 loadCache：DAO 的缓存是进程级静态的，同一文件内前后两个测试共用。
/// 不清的话，上一条测试写的记忆会出现在这一条的注入段落里（表现为"空态用例
/// 读到别人的数据"），而库本身是干净的 —— 那种失败查起来最费时间。
Future<Database> _useRealSchema() async {
  final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath,
      options: OpenDatabaseOptions(singleInstance: false));
  await DbInit.createSchemaForTesting(db);
  _applyOverrides(db);
  await HostsDao.loadCache();
  await HostMemoriesDao.loadCache();
  await HostDraftsDao.loadCache();
  await RunbookDraftsDao.loadCache();
  await RunbooksDao.loadCache();
  await RunbookSchedulesDao.loadCache();
  await ChangeRecordsDao.loadCache();
  await AuditLogsDao.loadCache();
  return db;
}

HostConfig _host(String id, String group) => HostConfig.create(
      id: id,
      name: id,
      host: '10.0.0.1',
      username: 'root',
      authType: 'password',
      group: group,
    );

Future<void> _seedHosts(List<HostConfig> hosts) async {
  for (final h in hosts) {
    await HostsDao.upsert(h);
  }
}

Future<ChangeRecord> _change(
  String id,
  String command, {
  bool success = true,
  String taskId = 't-1',
  String hostId = 'local',
  DateTime? at,
}) async {
  final r = ChangeRecord(
    id: id,
    hostId: hostId,
    command: command,
    type: ChangeType.restartService,
    timestamp: at ?? DateTime.now(),
    success: success,
    taskId: taskId,
  );
  await ChangeRecordsDao.upsert(r);
  await ChangeRecordsDao.loadCache();
  return r;
}

Future<void> _commandRunbook(String id, String content,
        {RunbookType type = RunbookType.command}) async =>
    RunbooksDao.upsert(Runbook.create(
      id: id,
      name: id,
      icon: '🔍',
      type: type,
      category: RunbookCategory.inspection,
      content: content,
    ));

Future<void> _memory(
  String id,
  HostMemoryKind kind,
  String content, {
  String hostId = 'local',
  HostMemoryScope scope = HostMemoryScope.host,
  String? scopeId,
  double confidence = 1.0,
}) async {
  final now = DateTime.now();
  await HostMemoriesDao.upsertVersioned(HostMemory(
    id: id,
    scope: scope,
    // group 作用域的 scopeId 是组名，global 是 '*'（见 HostMemoriesDao.globalScopeId）
    scopeId: scopeId ??
        (scope == HostMemoryScope.group
            ? hostId
            : scope == HostMemoryScope.global
                ? '*'
                : hostId),
    hostId: hostId,
    kind: kind,
    memKey: 'k-$id',
    content: content,
    source: HostMemorySource.user,
    confidence: confidence,
    importance: 3,
    validFrom: now,
    createdAt: now,
    updatedAt: now,
  ));
}

/// 一段结构合法的 OpenSSH 私钥块（内容是无意义的填充，不是真实密钥）。
/// 校验只看 `-----BEGIN … PRIVATE KEY-----` 这一段结构，因此足够触发拦截。
const String pem = '''-----BEGIN OPENSSH PRIVATE KEY-----
b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtz
-----END OPENSSH PRIVATE KEY-----''';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Database db;
  late _ScriptedExecutor executor;

  setUp(() async {
    db = await _useRealSchema();
    executor = _ScriptedExecutor();
  });

  tearDown(() async {
    _applyOverrides(null);
    await db.close();
  });

  group('host_draft（AI 只出草案，凭据永不经过模型）', () {
    const base = {
      'name': 'web2',
      'host': '10.0.0.12',
      'username': 'deploy',
      'rationale': '与 web1 同组，来自主机记忆',
    };

    test('正常起草：只写草案表，hosts 表不新增，状态为 pending', () async {
      final r = await HostDraftTool()
          .execute(executor: executor, args: const ToolArgs(base));
      expect(r.success, isTrue, reason: r.error);

      final pending = await HostDraftsDao.getPending();
      expect(pending, hasLength(1));
      expect(pending.single.name, 'web2');
      expect(pending.single.status, HostDraftStatus.pending);

      expect(await db.query('hosts'), isEmpty,
          reason: '草案阶段绝不能落一条真连接');
    });

    test('任何凭据类参数直接失败，且不留下草案', () async {
      for (final key in ['password', 'private_key', 'passphrase', 'token']) {
        final r = await HostDraftTool().execute(
            executor: executor,
            args: ToolArgs({...base, key: 'p@ssw0rd-${key.length}'}));
        expect(r.success, isFalse, reason: '$key 必须被拒');
        expect(r.error, contains('凭据'));
      }
      expect(await HostDraftsDao.getPending(), isEmpty);
    });

    test('自由文本里的私钥块被拒（绕不过 schema）', () async {
      final r = await HostDraftTool().execute(executor: executor, args: const ToolArgs({
        ...base,
        'notes': '附私钥备用\n-----BEGIN OPENSSH PRIVATE KEY-----\nb3Blbg\n-----END OPENSSH PRIVATE KEY-----',
      }));
      expect(r.success, isFalse);
      expect(r.error, contains('私钥'));
      expect(await HostDraftsDao.getPending(), isEmpty);
    });

    test('缺 rationale / rationale 过短都失败（用户要有判断依据）', () async {
      final noWhy = await HostDraftTool().execute(
          executor: executor,
          args: const ToolArgs(
              {'name': 'w', 'host': '1.1.1.1', 'username': 'u'}));
      expect(noWhy.success, isFalse);

      final tooShort = await HostDraftTool().execute(
          executor: executor,
          args: const ToolArgs({
            'name': 'w',
            'host': '1.1.1.1',
            'username': 'u',
            'rationale': 'ok'
          }));
      expect(tooShort.success, isFalse);
    });

    test('host 带端口/空白被拒（避免拼出错误的连接串）', () async {
      for (final bad in ['10.0.0.12:2222', '10.0.0.12 web2', 'web 2.example.com']) {
        final r = await HostDraftTool().execute(
            executor: executor,
            args: ToolArgs({...base, 'host': bad}));
        expect(r.success, isFalse, reason: 'host="$bad" 必须被拒');
      }
      expect(await HostDraftsDao.getPending(), isEmpty);

      // IPv6 字面量含多个冒号，不能被端口检查误伤，否则 IPv6 主机无法起草
      final v6 = await HostDraftTool().execute(
          executor: executor,
          args: ToolArgs({...base, 'host': 'fe80::1'}));
      expect(v6.success, isTrue, reason: v6.error);
    });

    test('跳板机地址与用户必须成对', () async {
      final r = await HostDraftTool().execute(
          executor: executor,
          args: const ToolArgs({...base, 'jumpHost': '10.0.0.1'}));
      expect(r.success, isFalse);
      expect(r.error, contains('jumpUsername'));
    });
  });

  group('runbook_propose（AI 起草，用户确认后才入模板库）', () {
    test('草案进 runbook_drafts，不进 runbooks', () async {
      final r = await RunbookProposeTool().execute(
          executor: executor,
          args: const ToolArgs({
            'name': '发布 web',
            'category': 'deployment',
            'content': 'cd /srv/app && git pull && systemctl restart app',
          }));
      expect(r.success, isTrue, reason: r.error);

      final drafts = await RunbookDraftsDao.getPending();
      expect(drafts, hasLength(1));
      expect(drafts.single.status, RunbookDraftStatus.pending);
      expect(await db.query('runbooks'), isEmpty);
    });

    test('非法变量名被拒（否则执行时才炸）', () async {
      final r = await RunbookProposeTool().execute(
          executor: executor,
          args: const ToolArgs({
            'name': '带坏变量的模板',
            'category': 'maintenance',
            'content': 'systemctl restart {{app svc}} && ls {{1bad}}',
          }));
      expect(r.success, isFalse);
      expect(r.error, contains('变量名不合法'));
      expect(await RunbookDraftsDao.getPending(), isEmpty);
    });

    test('content 里塞私钥整块被拒（模板不保存密钥内容）', () async {
      // 脱敏而不是拒绝会让模板"看起来能用"：{{private_key}} 每次执行都要用户
      // 手输私钥，等于把密钥变成运行期参数。所以这里是拒绝。
      final r = await RunbookProposeTool().execute(
          executor: executor,
          args: ToolArgs({
            'name': '带私钥的模板',
            'category': 'deployment',
            'content':
                'ssh -i /dev/stdin root@10.0.0.1 uptime <<< "$pem"',
          }));
      expect(r.success, isFalse);
      expect(r.error, contains('私钥'));
      expect(await RunbookDraftsDao.getPending(), isEmpty);
    });

    test('description / rationale 里塞私钥同样被拒', () async {
      for (final field in ['description', 'rationale']) {
        final r = await RunbookProposeTool().execute(
            executor: executor,
            args: ToolArgs({
              'name': '模板',
              'category': 'deployment',
              'content': 'uptime',
              field: '说明 $pem 结束',
            }));
        expect(r.success, isFalse, reason: field);
        expect(r.error, contains('私钥'), reason: field);
      }
      expect(await RunbookDraftsDao.getPending(), isEmpty);
    });

    test('未知分类被拒并列出可用分类', () async {
      final r = await RunbookProposeTool().execute(
          executor: executor,
          args: const ToolArgs({
            'name': 'x',
            'category': 'nonsense',
            'content': 'uptime',
          }));
      expect(r.success, isFalse);
      expect(r.error, contains('deployment'));
    });
  });

  group('runbook_schedule（无人值守不得放开确认）', () {
    setUp(() => _commandRunbook('rb-1', 'df -h'));

    test('请求 fullAuto 被强制降为 ask', () async {
      final r = await RunbookScheduleTool().execute(
          executor: executor,
          args: const ToolArgs({
            'action': 'create',
            'runbookId': 'rb-1',
            'cron': '0 3 * * *',
            'permissionMode': 'fullAuto',
          }));
      expect(r.success, isTrue, reason: r.error);
      expect(r.output, contains('询问档'));

      final all = await RunbookSchedulesDao.getAll();
      expect(all, hasLength(1));
      expect(all.single.permissionMode.name, 'ask');
    });

    test('未指定权限档时默认 ask', () async {
      final r = await RunbookScheduleTool().execute(
          executor: executor,
          args: const ToolArgs({
            'action': 'create',
            'runbookId': 'rb-1',
            'intervalSeconds': 3600,
          }));
      expect(r.success, isTrue, reason: r.error);
      expect((await RunbookSchedulesDao.getAll()).single.permissionMode.name,
          'ask');
    });

    test('为不存在的工作流建计划被拒', () async {
      final r = await RunbookScheduleTool().execute(
          executor: executor,
          args: const ToolArgs({
            'action': 'create',
            'runbookId': 'ghost',
            'cron': '0 3 * * *',
          }));
      expect(r.success, isFalse);
      expect(await RunbookSchedulesDao.getAll(), isEmpty);
    });

    test('频率冲突与频率缺失都被拒', () async {
      final both = await RunbookScheduleTool().execute(
          executor: executor,
          args: const ToolArgs({
            'action': 'create',
            'runbookId': 'rb-1',
            'cron': '0 3 * * *',
            'intervalSeconds': 60,
          }));
      expect(both.success, isFalse);

      final neither = await RunbookScheduleTool().execute(
          executor: executor,
          args: const ToolArgs({'action': 'create', 'runbookId': 'rb-1'}));
      expect(neither.success, isFalse);
      expect(await RunbookSchedulesDao.getAll(), isEmpty);
    });

    test('非法 cron 被拒（不建永不触发的计划）', () async {
      final r = await RunbookScheduleTool().execute(
          executor: executor,
          args: const ToolArgs({
            'action': 'create',
            'runbookId': 'rb-1',
            'cron': 'not a cron',
          }));
      expect(r.success, isFalse);
      expect(await RunbookSchedulesDao.getAll(), isEmpty);
    });

    // 定时计划会在无人值守时自己执行命令，而 runbook_schedules 表只有
    // createdAt —— 没有审计行就永远查不出"这个计划是谁、什么时候建的"。
    test('建计划与停用都留审计，且不含变量正文', () async {
      final r = await RunbookScheduleTool().execute(
          executor: executor,
          args: const ToolArgs({
            'action': 'create',
            'runbookId': 'rb-1',
            'cron': '0 3 * * *',
            'hostIds': 'web1,web2',
            'variables': 'token=S3cretToken\npath=/srv/app',
          }));
      expect(r.success, isTrue, reason: r.error);

      var rows = await db.query('audit_logs',
          where: 'command LIKE ?', whereArgs: ['runbook_scheduled%']);
      // 按目标主机逐台落行：事后是从某一台机器的时间线反查，只记第一台
      // 会让 web2 查无此人。
      expect(rows, hasLength(2));
      expect(rows.every((e) => e['executed'] == 1), isTrue);
      expect(rows.map((e) => e['hostId']), containsAll(['web1', 'web2']));
      expect(rows.every((e) => e['safetyLevel'] == 'warn'), isTrue);

      // 审计表是明文可读的：变量的值可能就是口令，只留键名
      final joined = rows.map((e) => '${e['command']}${e['metadata']}').join();
      expect(joined, isNot(contains('S3cretToken')));
      expect(joined, contains('token'), reason: '键名要留着，否则参数不可查');

      final id = (await RunbookSchedulesDao.getAll()).single.id;
      expect(
          (await RunbookScheduleTool().execute(
                  executor: executor,
                  args: ToolArgs({
                    'action': 'toggle',
                    'id': id,
                    'enabled': false,
                  })))
              .success,
          isTrue);

      rows = await db.query('audit_logs',
          where: 'command LIKE ?', whereArgs: ['runbook_schedule_toggled%']);
      expect(rows, hasLength(2));
      // enabled 必须是切换后的值：记下切换前的状态等于把"停用"审计成"启用"
      expect(rows.every((e) => (e['metadata'] as String).contains('"enabled":false')),
          isTrue,
          reason: rows.map((e) => e['metadata']).join());
    });

    test('校验不过的建计划请求不留审计（没有写成功就不算发生过）', () async {
      await RunbookScheduleTool().execute(
          executor: executor,
          args: const ToolArgs({
            'action': 'create',
            'runbookId': 'ghost',
            'cron': '0 3 * * *',
          }));
      expect(await db.query('audit_logs'), isEmpty);
    });
  });

  group('runbook_run（不嵌套、不越权、不绕过安全门）', () {
    test('agent 型不能由工具启动（避免嵌套 ReAct 死锁）', () async {
      await _commandRunbook('rb-agent', '检查磁盘', type: RunbookType.agent);
      final r = await RunbookRunTool().execute(
          executor: executor, args: const ToolArgs({'runbookId': 'rb-agent'}));
      expect(r.success, isFalse);
      expect(r.error, contains('agent'));
      expect(executor.commands, isEmpty, reason: '必须在下发命令之前就拒掉');
    });

    test('blocked 命令不下发到 executor', () async {
      await _commandRunbook('rb-blocked', 'rm -rf /');
      final r = await RunbookRunTool().execute(
          executor: executor, args: const ToolArgs({'runbookId': 'rb-blocked'}));
      expect(r.success, isFalse);
      expect(executor.commands, isEmpty);
    });

    test('变量未填齐时拒绝执行并列出缺哪些', () async {
      await _commandRunbook('rb-var', 'cd {{app_dir}} && ./deploy.sh');
      final r = await RunbookRunTool()
          .execute(executor: executor, args: const ToolArgs({'runbookId': 'rb-var'}));
      expect(r.success, isFalse);
      expect(r.error, contains('app_dir'));
      expect(executor.commands, isEmpty);
    });

    test('command 型变量替换后执行', () async {
      await _commandRunbook('rb-ok', 'cd {{app_dir}} && git pull');
      final r = await RunbookRunTool().execute(
          executor: executor,
          args: const ToolArgs({'runbookId': 'rb-ok', 'variables': 'app_dir=/srv/app'}));
      expect(r.success, isTrue, reason: r.error);
      expect(executor.commands, ['cd /srv/app && git pull']);
    });

    test('跨主机执行请求被拒（应改用 exec_on）', () async {
      await _commandRunbook('rb-cross', 'uptime');
      final r = await RunbookRunTool().execute(
          executor: executor,
          args: const ToolArgs({'runbookId': 'rb-cross', 'hostId': 'web9'}));
      expect(r.success, isFalse);
      expect(r.error, contains('exec_on'));
      expect(executor.commands, isEmpty);
    });

    test('封网期内修改性模板不下发，只读模板照常执行', () async {
      // 封网期此前只挡定时路径：交互式 runbook_run 是绕过口子，
      // 一条模板就能在封网期改主机，比 exec_on 更隐蔽（没有"多机"提示）。
      final h = DateTime.now().hour;
      await ChangeWindowService.save(ChangeWindowConfig(
        enabled: true,
        startHour: (h + 1) % 24,
        endHour: (h + 2) % 24,
      ));
      addTearDown(() =>
          ChangeWindowService.save(const ChangeWindowConfig(enabled: false)));

      await _commandRunbook('rb-write', 'systemctl restart app');
      final blocked = await RunbookRunTool().execute(
          executor: executor, args: const ToolArgs({'runbookId': 'rb-write'}));
      expect(blocked.success, isFalse);
      expect(blocked.error, contains('封网期'));
      expect(executor.commands, isEmpty, reason: '封网期不得下发修改性命令');
      expect(await ChangeRecordsDao.getAll(), isEmpty, reason: '没执行就不该有台账');

      await _commandRunbook('rb-read', 'df -h');
      final allowed = await RunbookRunTool().execute(
          executor: executor, args: const ToolArgs({'runbookId': 'rb-read'}));
      expect(allowed.success, isTrue, reason: allowed.error);
      expect(executor.commands, ['df -h'], reason: '只读模板不受封网期影响');
    });
  });

  // risk_explainer 对 runbook_run 的承诺是"执行过的命令会记入审计与改动台账"。
  // 这两条链路必须在模板路径上真实存在，否则承诺是假的（用户按它做回滚决策）。
  group('runbook_run 的审计与变更台账', () {
    test('修改性模板执行后同时留审计（executed=1）与变更台账', () async {
      await _commandRunbook('rb-deploy', 'git pull && systemctl restart app');
      final r = await RunbookRunTool().execute(
          executor: executor, args: const ToolArgs({'runbookId': 'rb-deploy'}));
      expect(r.success, isTrue, reason: r.error);

      final rows = await db.query('audit_logs');
      // 发起（executed=0）+ 完成（executed=1）成对：崩溃/取消时仍能查到发起过什么。
      // 按 executed 分组断言，不按行序 —— 两行可能落在同一毫秒，排序不稳定。
      expect(rows, hasLength(2));
      expect(rows.every((e) => e['hostId'] == 'local'), isTrue);
      expect(rows.where((e) => e['executed'] == 0), hasLength(1));
      final done = rows.singleWhere((e) => e['executed'] == 1,
          orElse: () => fail('执行完成必须有 executed=1 的审计行'));
      expect(done['command'], contains('systemctl restart app'));
      expect(done['safetyLevel'], 'warn');
      expect(done['output'], contains('ok'));

      final ledger = await ChangeRecordsDao.getAll();
      expect(ledger, hasLength(1));
      expect(ledger.single.command, contains('systemctl restart app'));
      expect(ledger.single.success, isTrue);
    });

    test('只读模板留审计但不进变更台账（台账只记变更）', () async {
      await _commandRunbook('rb-df', 'df -h');
      final r = await RunbookRunTool().execute(
          executor: executor, args: const ToolArgs({'runbookId': 'rb-df'}));
      expect(r.success, isTrue, reason: r.error);

      final rows = await db.query('audit_logs');
      expect(rows, hasLength(2));
      expect(rows.where((e) => e['executed'] == 1), hasLength(1));
      expect(await ChangeRecordsDao.getAll(), isEmpty);
    });

    test('被安全策略拦截时只留发起痕迹，不写台账', () async {
      await _commandRunbook('rb-blocked2', 'rm -rf /');
      final r = await RunbookRunTool().execute(
          executor: executor, args: const ToolArgs({'runbookId': 'rb-blocked2'}));
      expect(r.success, isFalse);

      final rows = await db.query('audit_logs');
      expect(rows, hasLength(1), reason: '拦截也要留一条：命令发起过就得可追溯');
      expect(rows.single['executed'], 0);
      expect(rows.single['safetyLevel'], 'blocked');
      expect(await ChangeRecordsDao.getAll(), isEmpty);
    });

    test('变量未填齐的拒绝发生在任何落库之前', () async {
      await _commandRunbook('rb-var2', 'cd {{app_dir}} && ./deploy.sh');
      final r = await RunbookRunTool().execute(
          executor: executor, args: const ToolArgs({'runbookId': 'rb-var2'}));
      expect(r.success, isFalse);
      expect(await db.query('audit_logs'), isEmpty);
      expect(await ChangeRecordsDao.getAll(), isEmpty);
    });

    test('执行抛异常时不写台账，审计仍留发起痕迹', () async {
      await _commandRunbook('rb-boom', 'systemctl restart app');
      final boom = _ThrowingExecutor();
      final r = await RunbookRunTool()
          .execute(executor: boom, args: const ToolArgs({'runbookId': 'rb-boom'}));
      expect(r.success, isFalse);

      final rows = await db.query('audit_logs');
      expect(rows, hasLength(2));
      expect(rows.every((e) => e['executed'] == 0), isTrue,
          reason: '异常路径判不出命令是否真的进过 shell，两条都保持 executed=0');
      expect(rows.map((e) => e['output'].toString()),
          anyElement(contains('执行中断')));
    });

    test('时间线不把发起行报成"已拦截"', () async {
      // 审计是成对写的（发起 executed=0 / 完成 executed=1）。早先时间线把
      // executed=0 一律印成"已拦截"，于是每条成功执行的 warn 模板都会凭空
      // 多出一条拦截记录 —— 而 audit_query 正是用来回答"这台机器被改过什么"，
      // 虚构的拦截会让人以为变更被挡住过。
      await _commandRunbook('rb-tl', 'git pull && systemctl restart app');
      final r = await RunbookRunTool().execute(
          executor: executor, args: const ToolArgs({'runbookId': 'rb-tl'}));
      expect(r.success, isTrue, reason: r.error);

      final out = (await AuditQueryTool()
              .execute(executor: executor, args: const ToolArgs({'source': 'audit'})))
          .output;
      expect(out, contains('systemctl restart app'));
      expect(out, contains('已执行'));
      expect(out, contains('发起'), reason: '发起行要如实标成发起');
      expect(out, isNot(contains('已拦截')),
          reason: '这次执行没被拦过，时间线不得出现拦截');
    });

    test('真被拦下的模板在时间线里仍看得见', () async {
      await _commandRunbook('rb-tl-blocked', 'rm -rf /');
      await RunbookRunTool().execute(
          executor: executor, args: const ToolArgs({'runbookId': 'rb-tl-blocked'}));

      final out = (await AuditQueryTool()
              .execute(executor: executor, args: const ToolArgs({'source': 'audit'})))
          .output;
      expect(out, contains('未执行'), reason: '带拦截原因的行不得被标成已执行');
      expect(out, isNot(contains('已执行')),
          reason: '只有一条未落地的审计行，不该出现"已执行"');
    });
  });

  group('audit_query / host_inventory（接已有数据，空态不报错）', () {
    test('无数据时返回明确空态而不是失败', () async {
      final r = await AuditQueryTool()
          .execute(executor: executor, args: const ToolArgs({}));
      expect(r.success, isTrue, reason: r.error);
      expect(r.output, contains('没有相关操作记录'));
    });

    test('变更台账进入时间线，且可按命令子串过滤', () async {
      final now = DateTime.now();
      await _change('cr-1', 'systemctl restart nginx');
      await _change('cr-2', 'crontab -l', at: now.subtract(const Duration(hours: 2)));

      final all = await AuditQueryTool()
          .execute(executor: executor, args: const ToolArgs({}));
      expect(all.success, isTrue, reason: all.error);
      expect(all.output, contains('systemctl restart nginx'));
      expect(all.output, contains('crontab -l'));

      final filtered = await AuditQueryTool().execute(
          executor: executor,
          args: const ToolArgs({'commandContains': 'nginx'}));
      expect(filtered.output, contains('systemctl'));
      expect(filtered.output, isNot(contains('crontab')));
    });

    test('未知 source 被拒，不静默当成 all', () async {
      final r = await AuditQueryTool()
          .execute(executor: executor, args: const ToolArgs({'source': 'evrythng'}));
      expect(r.success, isFalse);
    });

    // 拼错的 hostId 若只回一句"没有记录"，模型会据此断定"没人动过这台机器"，
    // 而真实记录在另一台上——这是排查事故里最有杀伤力的假阴性。
    test('hostId 拼错时必须说明"查的不是已知主机"，不能报成没有记录', () async {
      await _seedHosts([_host('web1', '生产')]);
      await AuditLogger.log(
          hostId: 'web1',
          command: 'systemctl restart nginx',
          safetyLevel: 'warn',
          executed: true);

      final r = await AuditQueryTool().execute(
          executor: executor, args: const ToolArgs({'hostId': 'web-1'}));
      expect(r.success, isTrue);
      expect(r.output, contains('不是任何已登记主机'));
      expect(r.output, contains('web1'), reason: '给出可用 id，下一轮才能自己改对');

      // 对照：真存在的 id 走正常路径，不该带这句提醒
      final ok = await AuditQueryTool().execute(
          executor: executor, args: const ToolArgs({'hostId': 'web1'}));
      expect(ok.output, contains('systemctl restart nginx'));
      expect(ok.output, isNot(contains('不是任何已登记主机')));

      // 本机哨兵本来就不在主机表里，不能被误报
      final local = await AuditQueryTool()
          .execute(executor: executor, args: const ToolArgs({'hostId': 'local'}));
      expect(local.output, isNot(contains('不是任何已登记主机')));
    });

    test('inventory 默认不展开主机清单，include=all 才展开', () async {
      await _seedHosts([_host('web1', '生产'), _host('web2', '生产')]);

      final def = await HostInventoryTool()
          .execute(executor: executor, args: const ToolArgs({}));
      expect(def.success, isTrue, reason: def.error);
      expect(def.output, contains('## 主机'));
      expect(def.output, isNot(contains('## 已知主机')));

      final all = await HostInventoryTool()
          .execute(executor: executor, args: const ToolArgs({'include': 'all'}));
      expect(all.output, contains('## 已知主机'));
      expect(all.output, contains('web2'));
    });

    test('include 拼错时明确告知，不静默少给段落', () async {
      final r = await HostInventoryTool()
          .execute(executor: executor, args: const ToolArgs({'include': 'memry'}));
      expect(r.success, isTrue);
      expect(r.output, contains('未识别的段'));
    });
  });

  group('候选抽取 → 勾选落库 → 注入', () {
    test('发布类变更抽成候选，普通查询命令不抽，同 key 只留一条', () async {
      await _change('cr-a', 'systemctl restart nginx');
      await _change('cr-b', 'ls -la /var/log');
      await _change('cr-c', 'npm run build');

      final out = await HostMemoryExtractor.fromChangeRecords(
          hostId: 'local', taskId: 't-1');
      final text = out.map((c) => c.content).join('\n');
      expect(text, isNotEmpty);
      expect(text, isNot(contains('ls -la')));
      expect(out.where((c) => c.memKey == 'deployment.command'), hasLength(1),
          reason: '否则候选卡会被同一条"发布方式"刷满');
    });

    test('失败的变更不抽候选（R5：只有成功事实可沉淀）', () async {
      await _change('cr-fail', 'systemctl restart nginx', success: false);
      expect(
          await HostMemoryExtractor.fromChangeRecords(
              hostId: 'local', taskId: 't-1'),
          isEmpty);
    });

    test('别的任务的变更不会被混进来（R3：按 taskId 隔离）', () async {
      await _change('cr-other', 'systemctl restart nginx', taskId: 't-other');
      expect(
          await HostMemoryExtractor.fromChangeRecords(
              hostId: 'local', taskId: 't-mine'),
          isEmpty);
    });

    test('超长发布命令截断后仍能落库，不得"卡片能勾、提交被拒"', () async {
      // 早先版本按 maxContentChars 截命令正文，再拼上"发布用到："标签，
      // 于是候选正文比上限长 5 个字符：卡片上看起来完全正常，用户勾选后被
      // commit 以"内容过长（505 > 500）"退回——为一个自己没写错的长度问题
      // 让用户改写，是最差的返工。
      const long = 'docker compose up -d --build '; // 触发发布模式的前缀
      final cmd = '$long${'--scale web=1 ' * 90}';
      expect(cmd.length, greaterThan(HostMemoryRules.maxContentChars),
          reason: '用例前提：命令本身必须超限');
      await _change('cr-long', cmd);

      final candidates = await HostMemoryExtractor.fromChangeRecords(
          hostId: 'local', taskId: 't-1');
      expect(candidates, hasLength(1));
      final candidate = candidates.single;
      expect(
          HostMemoryRules.validateContent(candidate.content).ok, isTrue,
          reason: '候选必须自带合法正文，不能把长度问题留给用户');
      expect(candidate.content.length,
          lessThanOrEqualTo(HostMemoryRules.maxContentChars));

      // 走真实提交路径：一条都不能被 dropped
      final dropped = <String>[];
      final written = await HostMemoryExtractor.commit(
          selected: candidates,
          hostId: 'local',
          taskId: 't-1',
          onDropped: dropped.addAll);
      expect(dropped, isEmpty, reason: dropped.join('；'));
      expect(written, 1);
    });

    test('截断不得切断代理对，否则孤立代理项会进库并污染每次注入', () async {
      // Dart 的 String 按 UTF-16 码元索引：恰好切在 emoji/生僻字中间会留下
      // 一个孤立代理项，它原样写进 host_memories，之后每次注入提示词都是乱码。
      // 构造：让 astral 字符正好落在截断点上（预算 = 500 - 标签 5 = 495）。
      const budget = HostMemoryRules.maxContentChars - '发布用到：'.length;
      // _clip 取 substring(0, budget-1)，判据看的是下标 budget-2，所以要让
      // 高代理位正好落在那一格（前缀 'git pull ' 占 9 个字符）。
      final cmd = 'git pull ${'a' * (budget - 11)}'
          '\ud835\uddf7' // 数学粗体小写 x（代理对）
          'zz';
      expect(cmd.codeUnitAt(budget - 2) >= 0xD800 &&
          cmd.codeUnitAt(budget - 2) <= 0xDBFF, isTrue,
          reason: '用例前提：截断点必须正好落在高代理位上');
      await _change('cr-surrogate', cmd);

      final candidates = await HostMemoryExtractor.fromChangeRecords(
          hostId: 'local', taskId: 't-1');
      expect(candidates, hasLength(1));
      final units = candidates.single.content.codeUnits;
      for (var i = 0; i < units.length; i++) {
        final u = units[i];
        if (u >= 0xD800 && u <= 0xDBFF) {
          final next = i + 1 < units.length ? units[i + 1] : 0;
          expect(next >= 0xDC00 && next <= 0xDFFF, isTrue,
              reason: '第 $i 个码元是高代理位，后面必须紧跟低代理位');
        } else {
          expect(u >= 0xDC00 && u <= 0xDFFF, isFalse,
              reason: '第 $i 个码元是孤立低代理位');
        }
      }
    });

    test('只有密钥开头的残片也不能进记忆（截断救不回，直接不出候选）', () async {
      // 成对匹配的漏洞：贴了密钥开头的命令，BEGIN 在而 END 在 500 字符之外，
      // 早先判据认不出来。现在按头部标记整条拒掉，不做"截一半存下来"的抢救。
      const head = '-----BEGIN OPENSSH PRIVATE KEY-----';
      const cmd = 'git pull && echo "$head b3Blbl9zc2g_key_material" > /tmp/k';
      await _change('cr-pemhead', cmd);
      expect(
          await HostMemoryExtractor.fromChangeRecords(
              hostId: 'local', taskId: 't-1'),
          isEmpty);
      // 同一判据也管住用户手写的记忆正文（面板与 memory_remember 同一入口）
      expect(HostMemoryRules.validateContent('备注 $head').ok, isFalse);
    });

    test('勾选确认后落库为真记忆，审计只记数量不记正文', () async {
      await _change('cr-x', 'docker compose up -d');
      final candidates = await HostMemoryExtractor.fromChangeRecords(
          hostId: 'local', taskId: 't-1');
      expect(candidates, isNotEmpty);

      final written = await HostMemoryExtractor.commit(
          selected: candidates, hostId: 'local', taskId: 't-1');
      expect(written, candidates.length);

      final memories = HostMemoriesDao.candidatesForHost(hostId: 'local');
      expect(memories, hasLength(candidates.length));
      expect(memories.first.source, HostMemorySource.task);
      expect(memories.first.confidence, 1.0, reason: '用户勾选即视为已确认');

      final rows = await db.query('audit_logs',
          where: 'command = ?', whereArgs: ['memory_task_commit']);
      expect(rows, hasLength(1));
      final meta = rows.single['metadata'] as String;
      expect(meta, contains('count'));
      expect(meta, isNot(contains('docker')), reason: '正文不进审计表');
    });

    test('注入段落含起止标记与"以实测为准"边界', () async {
      await _memory('mem-role', HostMemoryKind.role, '这台是生产 web 服务器');
      await _memory('mem-dep', HostMemoryKind.deployment, '发布用 ./build.sh');

      final block = HostMemoryInjection.build(hostId: 'local');
      expect(block, contains('【主机记忆】'));
      expect(block, contains('【/主机记忆】'));
      expect(block, contains('以实测为准'));
      expect(block, contains('【Agent 记忆】'), reason: '§7 两套记忆的分层说明');
      expect(block, contains('发布用 ./build.sh'));
    });

    test('分组记忆只对同组主机生效，host 作用域不外溢', () async {
      // 注入段落里的 group 由调用方从 HostConfig.group 解析后传入，所以这里
      // 必须显式给 group —— 只给 hostId 相当于测"未登记主机的降级路径"。
      await _memory('mem-group', HostMemoryKind.project, '组内标记 /srv-group-only',
          scope: HostMemoryScope.group, scopeId: '生产');
      await _memory('mem-host-only', HostMemoryKind.project, '仅 web2 /srv-web2-only',
          hostId: 'web2');

      expect(HostMemoryInjection.build(hostId: 'web3', group: '生产'),
          contains('/srv-group-only'));
      expect(HostMemoryInjection.build(hostId: 'web3', group: '测试'),
          isNot(contains('/srv-group-only')));
      expect(HostMemoryInjection.build(hostId: 'web3', group: '生产'),
          isNot(contains('/srv-web2-only')));
    });

    test('global 记忆对所有主机生效（含未登记主机）', () async {
      await _memory('mem-global', HostMemoryKind.convention, '全局标记 /global-only',
          scope: HostMemoryScope.global, hostId: 'local');

      expect(HostMemoryInjection.build(hostId: 'any-host'), contains('/global-only'));
      expect(HostMemoryInjection.build(hostId: 'another-host', group: '测试'),
          contains('/global-only'));
    });

    test('没有任何记忆时注入空串（不留空段落污染提示词）', () async {
      expect(HostMemoryInjection.build(hostId: 'never-used-host'), isEmpty);
    });
  });
}
