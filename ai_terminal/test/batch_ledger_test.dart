// 批量执行的变更台账（优化方案 B-2）。
//
// 改造前 `exec_batch` 的 kind 是 orchestration —— 既不在引擎
// `_recordToolFileChange` 的覆盖范围（文件工具专用），也不走 shell 命令
// 台账路径。结果是「在 N 台机上改了东西，台账里一条都没有」，
// 用户事后既查不到也回滚不了。
//
// 下面用真实 hostId + 唯一前缀，验证"每台一条、跳过未执行的台"。
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:ai_terminal/core/db_init.dart';
import 'package:ai_terminal/models/change_record.dart';
import 'package:ai_terminal/services/agent_host_registry.dart';
import 'package:ai_terminal/services/command_executor.dart';
import 'package:ai_terminal/services/daos.dart';
import 'package:ai_terminal/services/multi_host_executor.dart';

class _OkExecutor implements CommandExecutor {
  _OkExecutor({this.succeed = true});

  final bool succeed;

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
  }) async =>
      CommandResult(
        stdout: succeed ? 'ok' : '',
        stderr: succeed ? '' : 'boom',
        exitCode: succeed ? 0 : 1,
        duration: Duration.zero,
      );

  Future<String> runOnce(
    String command, {
    Duration timeout = const Duration(seconds: 5),
  }) async =>
      '';

  @override
  void writeToTerminal(String data) {}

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
        stderr: '',
        exitCode: 0,
        duration: Duration.zero,
      );
}

class _Registry extends AgentHostRegistry {
  _Registry(this.executors);

  final Map<String, CommandExecutor> executors;

  @override
  CommandExecutor? getExecutor(String hostId) => executors[hostId];
}

/// 台账已不再有全量内存缓存，只能从库里读回（每条测试用唯一前缀隔离）。
Future<List<ChangeRecord>> _recordsFor(String prefix) async {
  final all = await ChangeRecordsDao.getAll();
  return all.where((r) => r.hostId.startsWith(prefix)).toList();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const cmd = 'systemctl restart nginx';

  // MultiHostExecutor 经 ChangeRecordService.record 直接落库（写失败会 warn 后
  // 忽略），因此必须注入真实内存库 + 生产 schema，否则台账为空。
  late Database db;
  setUpAll(() async {
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath,
        options: OpenDatabaseOptions(singleInstance: false));
    await DbInit.createSchemaForTesting(db);
    ChangeRecordsDao.databaseOverride = db;
  });
  tearDownAll(() async {
    ChangeRecordsDao.databaseOverride = null;
    await db.close();
  });

  test('批量执行后每台产生一条台账', () async {
    const p = 'batchtest_1_';
    final ex = MultiHostExecutor(_Registry({
      '${p}h1': _OkExecutor(),
      '${p}h2': _OkExecutor(),
    }));

    await ex.executeBatch(['${p}h1', '${p}h2'], cmd);

    final mine = await _recordsFor(p);
    expect(mine.length, 2, reason: '应在两台主机上各记一条');
    expect(mine.map((r) => r.hostId).toSet(), {'${p}h1', '${p}h2'});
    for (final r in mine) {
      expect(r.command, cmd);
    }
  });

  test('blocked 命令不执行也不记账', () async {
    const p = 'batchtest_2_';
    final ex = MultiHostExecutor(_Registry({
      '${p}h1': _OkExecutor(),
    }));

    await ex.executeBatch(['${p}h1'], 'rm -rf /');

    expect(await _recordsFor(p), isEmpty, reason: '被拦截的命令不该进台账');
  });

  test('只读命令不进台账', () async {
    const p = 'batchtest_3_';
    final ex = MultiHostExecutor(_Registry({
      '${p}h1': _OkExecutor(),
      '${p}h2': _OkExecutor(),
    }));

    await ex.executeBatch(['${p}h1', '${p}h2'], 'ls -la');

    expect(await _recordsFor(p), isEmpty, reason: '只读命令走并行路径，不记账');
  });

  test('stopOnFailure 停止后的主机不记账', () async {
    const p = 'batchtest_4_';
    final ex = MultiHostExecutor(_Registry({
      '${p}h1': _OkExecutor(succeed: false),
      '${p}h2': _OkExecutor(),
    }));

    await ex.executeBatch(
      ['${p}h1', '${p}h2'],
      cmd,
      stopOnFailure: true,
    );

    final mine = await _recordsFor(p);
    expect(mine.length, 1, reason: '只记真正执行过的 h1');
    expect(mine.first.hostId, '${p}h1');
  });

  test('主机未连接时不记账', () async {
    const p = 'batchtest_5_';
    final ex = MultiHostExecutor(_Registry({})); // 全部未连接

    await ex.executeBatch(['${p}h1'], cmd);

    expect(await _recordsFor(p), isEmpty, reason: '未连接的主机没有产生任何变更');
  });

  test('失败的执行也记账（用户需要知道哪台失败了）', () async {
    const p = 'batchtest_6_';
    final ex = MultiHostExecutor(_Registry({
      '${p}h1': _OkExecutor(succeed: false),
    }));

    await ex.executeBatch(['${p}h1'], cmd);

    final mine = await _recordsFor(p);
    expect(mine.length, 1);
    expect(mine.first.success, isFalse);
  });

  test('批量台账带上任务 id（否则任务级回滚聚不到一起）', () async {
    const p = 'batchtest_7_';
    final ex = MultiHostExecutor(_Registry({
      '${p}h1': _OkExecutor(),
      '${p}h2': _OkExecutor(),
    }))
      ..operationIdProvider = () => 'task-abc';

    await ex.executeBatch(['${p}h1', '${p}h2'], cmd);

    final mine = await _recordsFor(p);
    expect(mine.length, 2);
    for (final r in mine) {
      expect(r.conversationId, 'task-abc',
          reason: '同一次任务的批量变更必须能按会话 id 归组');
    }
  });

  test('没有任务 id 提供者时仍照常落库（不能因为归组信息缺失就丢记录）', () async {
    const p = 'batchtest_8_';
    final ex = MultiHostExecutor(_Registry({'${p}h1': _OkExecutor()}));

    await ex.executeBatch(['${p}h1'], cmd);

    final mine = await _recordsFor(p);
    expect(mine.length, 1);
    expect(mine.first.conversationId, isNull);
  });
}
