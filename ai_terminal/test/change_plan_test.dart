import 'dart:io';

import 'package:ai_terminal/models/change_plan.dart';
import 'package:ai_terminal/models/host_profile.dart';
import 'package:ai_terminal/services/change_plan_service.dart';
import 'package:ai_terminal/services/daos.dart';
import 'package:ai_terminal/utils/unified_diff.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _profilesTable = '''
  CREATE TABLE host_profiles (
    hostId TEXT PRIMARY KEY,
    collectedAt INTEGER NOT NULL,
    os TEXT,
    kernel TEXT,
    initSystem TEXT,
    packageManager TEXT,
    shell TEXT,
    hostname TEXT,
    timezone TEXT,
    summaryJson TEXT NOT NULL DEFAULT '{}',
    baselineHash TEXT,
    previousJson TEXT,
    previousCollectedAt INTEGER
  )
''';

const _plansTable = '''
  CREATE TABLE change_plans (
    id TEXT PRIMARY KEY,
    taskId TEXT NOT NULL,
    hostId TEXT NOT NULL,
    targetType TEXT NOT NULL,
    target TEXT NOT NULL,
    command TEXT,
    toolName TEXT,
    riskLevel TEXT NOT NULL,
    planJson TEXT NOT NULL DEFAULT '{}',
    status TEXT NOT NULL,
    createdAt INTEGER NOT NULL,
    approvedAt INTEGER,
    expiresAt INTEGER
  )
''';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  group('unified diff', () {
    test('相同内容不产生 +/-', () {
      final result = UnifiedDiff.build('a\nb\n', 'a\nb\n');
      expect(result.additions, 0);
      expect(result.deletions, 0);
      expect(result.text.trim(), isEmpty);
    });

    test('替换一行生成带上下文的 hunk', () {
      final result = UnifiedDiff.build(
        'line1\nline2\nline3\n',
        'line1\nline2 changed\nline3\n',
        path: '/etc/app.conf',
      );
      expect(result.additions, 1);
      expect(result.deletions, 1);
      expect(result.text, contains('--- /etc/app.conf'));
      expect(result.text, contains('+++ /etc/app.conf'));
      expect(result.text, contains('-line2'));
      expect(result.text, contains('+line2 changed'));
      expect(result.text, contains(' line1'));
      expect(result.text, contains('@@'));
    });

    test('新建文件全部算新增', () {
      final result = UnifiedDiff.build('', 'a\nb\n', path: 'x.conf');
      expect(result.additions, 2);
      expect(result.deletions, 0);
      expect(result.text, contains('+a'));
      expect(result.text, contains('+b'));
    });

    test('大文件降级为整体删除/新增且标注截断', () {
      final oldText =
          List.generate(900, (i) => 'old$i${'x' * 40}').join('\n');
      final newText =
          List.generate(900, (i) => 'new$i${'y' * 40}').join('\n');
      final result = UnifiedDiff.build(oldText, newText);
      expect(result.deletions, 900);
      expect(result.additions, 900);
      expect(result.truncated, isTrue);
    });
  });

  group('变更计划', () {
    late Database db;
    late Directory temp;
    late ChangePlanService service;

    setUp(() async {
      db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath,
          options: OpenDatabaseOptions(singleInstance: false));
      await db.execute(_plansTable);
      ChangePlansDao.databaseOverride = db;
      await ChangePlansDao.loadCache();
      temp = await Directory.systemTemp.createTemp('plan_test_');
      service = ChangePlanService();
    });

    tearDown(() async {
      ChangePlansDao.databaseOverride = null;
      await db.close();
      if (temp.existsSync()) temp.deleteSync(recursive: true);
    });

    test('file_write 计划包含 diff、影响面与回滚说明', () async {
      final file = File('${temp.path}/app.conf')
        ..writeAsStringSync('port=80\n');

      final plan = await service.buildForFileTool(
        taskId: 't1',
        hostId: 'local',
        toolName: 'file_write',
        args: {'path': file.path, 'content': 'port=8080\n'},
        executor: null,
        isLocal: true,
        localFilePath: true,
      );

      expect(plan, isNotNull);
      expect(plan!.target, file.path);
      expect(plan.affectedFiles, contains(file.path));
      expect(plan.hasDiff, isTrue);
      expect(plan.totalAdditions, 1);
      expect(plan.totalDeletions, 1);
      expect(plan.rollbackPlan, contains('checkpoint'));
      expect(plan.verifyPlan, isNotEmpty);

      final saved = await ChangePlansDao.getById(plan.id);
      expect(saved, isNotNull);
      expect(saved!.targetType, ChangePlanTargetType.file);
    });

    test('file_patch 计划 diff 精确反映替换', () async {
      final file = File('${temp.path}/app-settings.txt')
        ..writeAsStringSync('worker_processes 1;\n');
      final plan = await service.buildForFileTool(
        taskId: 't2',
        hostId: 'local',
        toolName: 'file_patch',
        args: {
          'path': file.path,
          'old': 'worker_processes 1;',
          'new': 'worker_processes 4;',
        },
        executor: null,
        isLocal: true,
        localFilePath: true,
      );
      expect(plan!.diffs.single.unified, contains('+worker_processes 4;'));
      expect(plan.diffs.single.unified, contains('-worker_processes 1;'));
      // 没有对应校验器 → 预检必须明确不可用，不能假装通过
      expect(plan.dryRun?.available, isFalse);
      expect(plan.dryRun?.success, isNull);
      expect(plan.dryRun?.unavailableReason, isNotNull);
    });

    test('shell 命令计划识别服务目标并给出验证项', () async {
      final plan = await service.buildForCommand(
        taskId: 't3',
        hostId: 'local',
        command: 'systemctl restart nginx',
        risk: ChangePlanRisk.warn,
        executor: null,
        isLocal: true,
      );
      expect(plan.targetType, ChangePlanTargetType.service);
      expect(plan.target, 'nginx');
      expect(plan.affectedServices, contains('nginx'));
      expect(plan.verifyPlan.join(' '), contains('systemctl is-active nginx'));
      expect(plan.dryRun?.available, isFalse);
    });

    test('计划状态更新落库', () async {
      final plan = await service.buildForCommand(
        taskId: 't4',
        hostId: 'local',
        command: 'rm -rf /tmp/foo',
        risk: ChangePlanRisk.blocked,
        executor: null,
        isLocal: true,
      );
      await service.markStatus(plan.id, ChangePlanStatus.rejected);
      final saved = await ChangePlansDao.getById(plan.id);
      expect(saved!.status, ChangePlanStatus.rejected);
    });
  });

  group('影响面画像校验', () {
    late Database db;
    late ChangePlanService service;

    setUp(() async {
      db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath,
          options: OpenDatabaseOptions(singleInstance: false));
      await db.execute(_plansTable);
      await db.execute(_profilesTable);
      ChangePlansDao.databaseOverride = db;
      HostProfilesDao.databaseOverride = db;
      await ChangePlansDao.loadCache();
      await HostProfilesDao.loadCache();
      service = ChangePlanService();
    });

    tearDown(() async {
      // 清空画像缓存，避免污染同文件其他用例
      await db.delete('host_profiles');
      await HostProfilesDao.loadCache();
      HostProfilesDao.databaseOverride = null;
      ChangePlansDao.databaseOverride = null;
      await db.close();
    });

    test('画像缺失：保留路径推断并标记影响面未验证', () async {
      final plan = await service.buildForCommand(
        taskId: 't5',
        hostId: 'h-noprofile',
        command: 'systemctl restart nginx',
        risk: ChangePlanRisk.warn,
        executor: null,
        isLocal: false,
      );
      expect(plan.affectedServices, contains('nginx'));
      expect(plan.impactVerified, isFalse);
    });

    test('有画像：按画像收敛服务并标记已验证', () async {
      await HostProfilesDao.upsert(HostProfile(
        hostId: 'h-prof',
        collectedAt: DateTime.now(),
        services: const [
          HostServiceEntry(name: 'nginx', active: true, enabled: true),
          HostServiceEntry(name: 'sshd', active: true, enabled: true),
        ],
      ));
      await HostProfilesDao.loadCache();

      final filePlan = await service.buildForCommand(
        taskId: 't6',
        hostId: 'h-prof',
        command: 'sed -i s/80/8080/ /etc/nginx/nginx.conf',
        risk: ChangePlanRisk.warn,
        executor: null,
        isLocal: false,
      );
      expect(filePlan.impactVerified, isTrue);
      expect(filePlan.affectedServices, contains('nginx'));

      // 画像中不存在的服务：不能谎报“已验证”
      final unknown = await service.buildForCommand(
        taskId: 't7',
        hostId: 'h-prof',
        command: 'systemctl restart apache2',
        risk: ChangePlanRisk.warn,
        executor: null,
        isLocal: false,
      );
      expect(unknown.impactVerified, isFalse);
      expect(unknown.affectedServices, contains('apache2'));
    });

    test('有画像：路径推断出的服务不在画像中则剔除', () async {
      await HostProfilesDao.upsert(HostProfile(
        hostId: 'h-prof2',
        collectedAt: DateTime.now(),
        services: const [
          HostServiceEntry(name: 'sshd', active: true, enabled: true),
        ],
      ));
      await HostProfilesDao.loadCache();

      final plan = await service.buildForCommand(
        taskId: 't8',
        hostId: 'h-prof2',
        command: 'sed -i s/80/8080/ /etc/nginx/nginx.conf',
        risk: ChangePlanRisk.warn,
        executor: null,
        isLocal: false,
      );
      expect(plan.impactVerified, isTrue);
      expect(plan.affectedServices, isNot(contains('nginx')));
    });
  });
}
