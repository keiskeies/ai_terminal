import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:ai_terminal/core/credentials_store.dart';
import 'package:ai_terminal/core/db_init.dart';
import 'package:ai_terminal/services/conversation_service.dart';
import 'package:ai_terminal/services/daos.dart';
import 'package:ai_terminal/services/host_deletion_service.dart';

const _securityChannel = MethodChannel('com.keiskei.aiterminal/security');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late TestDefaultBinaryMessenger messenger;

  setUp(() async {
    messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_securityChannel, (call) async {
      if (call.method == 'getMasterKey') return Uint8List(32);
      return null;
    });
    CredentialsStore.resetForTesting();
    FlutterSecureStorage.setMockInitialValues({
      'cred:h1:password': 'pw-1',
      'cred:h1:apiKey': 'ak-1',
      'cred:h2:apiKey': 'ak-2',
      'app:setting': 'keep',
    });
    dir = await Directory.systemTemp.createTemp('wp2_host_deletion_');
    await DbInit.initDesktopForTesting(
      p.join(dir.path, 'app_data.db'),
      password: 'wp2-test-password',
    );
    await CredentialsStore.init();
    ConversationService().resetForTesting();
  });

  tearDown(() async {
    messenger.setMockMethodCallHandler(_securityChannel, null);
    ConversationService().resetForTesting();
    CredentialsStore.resetForTesting();
    await DbInit.resetForTesting();
    await dir.delete(recursive: true);
  });

  Future<int> count(String table) async =>
      (await DbInit.db.rawQuery('SELECT count(*) AS n FROM $table')).first['n']
          as int;

  test('deleteHost：事务级联清掉 hostId 归属表 + 全 type 凭据，共享数据只清溯源', () async {
    final db = DbInit.db;
    final now = DateTime.now().millisecondsSinceEpoch;

    await db.insert('hosts', {
      'id': 'h1',
      'name': 'web-1',
      'host': '10.0.0.1',
      'port': 22,
      'username': 'root',
      'authType': 'password',
      'createdAt': now,
    });
    await db.insert('hosts', {
      'id': 'h2',
      'name': 'web-2',
      'host': '10.0.0.2',
      'port': 22,
      'username': 'root',
      'authType': 'password',
      'createdAt': now,
    });

    await db.insert('conversations', {
      'id': 'conv1',
      'hostId': 'h1',
      'title': '用 h1',
      'createdAt': now,
      'updatedAt': now,
    });
    await db.insert('conversations', {
      'id': 'conv2',
      'hostId': 'h2',
      'title': '用 h2',
      'createdAt': now,
      'updatedAt': now,
    });
    await db.insert('chat_sessions', {
      'id': 'cs1',
      'hostId': 'h1',
      'createdAt': now,
      'updatedAt': now,
    });
    await db.insert('chat_sessions', {
      'id': 'cs2',
      'hostId': 'h2',
      'createdAt': now,
      'updatedAt': now,
    });
    await db.insert('change_records', {
      'id': 'cr1',
      'hostId': 'h1',
      'command': 'ls',
      'type': 'other',
      'timestamp': now,
      'success': 1,
    });
    await db.insert('change_records', {
      'id': 'cr2',
      'hostId': 'h2',
      'command': 'ls',
      'type': 'other',
      'timestamp': now,
      'success': 1,
    });
    await db.insert('audit_logs', {
      'timestamp': now,
      'hostId': 'h1',
      'command': 'ls',
      'safetyLevel': 'safe',
      'executed': 1,
    });
    await db.insert('audit_logs', {
      'timestamp': now,
      'hostId': 'h2',
      'command': 'ls',
      'safetyLevel': 'safe',
      'executed': 1,
    });
    await db.insert('command_history', {
      'command': 'ls',
      'hostId': 'h1',
      'usedAt': now,
      'useCount': 1,
    });
    await db.insert('command_history', {
      'command': 'pwd',
      'hostId': 'h2',
      'usedAt': now,
      'useCount': 1,
    });
    await db.insert('host_profiles', {
      'hostId': 'h1',
      'collectedAt': now,
      'summaryJson': '{}',
    });
    await db.insert('host_profiles', {
      'hostId': 'h2',
      'collectedAt': now,
      'summaryJson': '{}',
    });
    await db.insert('change_plans', {
      'id': 'plan1',
      'taskId': 't1',
      'hostId': 'h1',
      'targetType': 'command',
      'target': 'ls',
      'riskLevel': 'info',
      'status': 'pending',
      'createdAt': now,
    });
    await db.insert('change_plans', {
      'id': 'plan2',
      'taskId': 't2',
      'hostId': 'h2',
      'targetType': 'command',
      'target': 'ls',
      'riskLevel': 'info',
      'status': 'pending',
      'createdAt': now,
    });
    await db.insert('managed_jobs', {
      'id': 'job1',
      'hostId': 'h1',
      'command': 'sleep 1',
      'status': 'running',
      'startedAt': now,
    });
    await db.insert('managed_jobs', {
      'id': 'job2',
      'hostId': 'h2',
      'command': 'sleep 1',
      'status': 'running',
      'startedAt': now,
    });

    // checkpoint + entries（entries 没有 hostId，靠 checkpointId）
    await db.insert('task_checkpoints', {
      'id': 'cp1',
      'taskId': 't1',
      'hostId': 'h1',
      'status': 'committed',
      'createdAt': now,
    });
    await db.insert('task_checkpoints', {
      'id': 'cp2',
      'taskId': 't2',
      'hostId': 'h2',
      'status': 'committed',
      'createdAt': now,
    });
    await db.insert('checkpoint_entries', {
      'id': 'e1',
      'checkpointId': 'cp1',
      'kind': 'file',
      'target': '/a',
      'sequence': 1,
      'createdAt': now,
    });
    await db.insert('checkpoint_entries', {
      'id': 'e2',
      'checkpointId': 'cp2',
      'kind': 'file',
      'target': '/b',
      'sequence': 1,
      'createdAt': now,
    });

    // 定时 runbook：sched1 共享 h1+h2 → 只剩 h2；sched2 仅 h1 → 连 runs 删
    await db.insert('runbook_schedules', {
      'id': 'sched1',
      'runbookId': 'rb1',
      'hostIds': '["h1","h2"]',
      'permissionMode': 'ask',
      'createdAt': now,
    });
    await db.insert('runbook_schedules', {
      'id': 'sched2',
      'runbookId': 'rb1',
      'hostIds': '["h1"]',
      'permissionMode': 'ask',
      'createdAt': now,
    });
    await db.insert('runbook_runs', {
      'id': 'run1',
      'scheduleId': 'sched1',
      'runbookId': 'rb1',
      'startedAt': now,
      'status': 'success',
    });
    await db.insert('runbook_runs', {
      'id': 'run2',
      'scheduleId': 'sched2',
      'runbookId': 'rb1',
      'startedAt': now,
      'status': 'success',
    });

    // 草案只按来源会话归属
    await db.insert('host_drafts', {
      'id': 'hd1',
      'name': 'd1',
      'host': 'x',
      'username': 'u',
      'sourceConversationId': 'conv1',
      'createdAt': now,
    });
    await db.insert('host_drafts', {
      'id': 'hd2',
      'name': 'd2',
      'host': 'x',
      'username': 'u',
      'sourceConversationId': 'conv2',
      'createdAt': now,
    });
    await db.insert('runbook_drafts', {
      'id': 'rd1',
      'name': 'd1',
      'content': 'x',
      'sourceConversationId': 'conv1',
      'createdAt': now,
    });
    await db.insert('runbook_drafts', {
      'id': 'rd2',
      'name': 'd2',
      'content': 'x',
      'sourceConversationId': 'conv2',
      'createdAt': now,
    });

    // 知识规范：只删 host 作用域的 h1 行；group/global 不动
    for (final row in [
      {'id': 'kr-host1', 'scope': 'host', 'host_id': 'h1'},
      {'id': 'kr-host2', 'scope': 'host', 'host_id': 'h2'},
      {'id': 'kr-group', 'scope': 'group', 'group_name': '默认'},
      {'id': 'kr-global', 'scope': 'global'},
    ]) {
      await db.insert('knowledge_rules', {
        ...row,
        'title': 't',
        'content': 'c',
        'createdAt': now,
        'updatedAt': now,
      });
    }

    // 记忆：host 作用域删除；group/global 的 hostId 只是溯源 → 清空保留
    for (final row in [
      {'id': 'hm-host1', 'scope': 'host', 'scopeId': 'h1', 'hostId': 'h1'},
      {'id': 'hm-host2', 'scope': 'host', 'scopeId': 'h2', 'hostId': 'h2'},
      {'id': 'hm-group1', 'scope': 'group', 'scopeId': '默认', 'hostId': 'h1'},
      {'id': 'hm-global1', 'scope': 'global', 'scopeId': '*', 'hostId': 'h1'},
    ]) {
      await db.insert('host_memories', {
        ...row,
        'kind': 'fact',
        'memKey': row['id'] as String,
        'content': 'c',
        'source': 'user',
        'validFrom': now,
        'createdAt': now,
        'updatedAt': now,
      });
    }

    // settings：仅 agentGoal:<hostId> 属于该主机
    for (final e in {
      'agentGoal:h1': '{"text":"goal-h1"}',
      'agentGoal:h2': '{"text":"goal-h2"}',
      'otherSetting': '1',
    }.entries) {
      await db.insert('settings', {'key': e.key, 'value': e.value});
    }

    await HostDeletionService.reloadAllCaches();

    final result = await HostDeletionService.deleteHost('h1');

    expect(result.hostDeleted, isTrue);
    expect(result.warnings, isEmpty);
    expect(result.credentialsDeleted, 2,
        reason: 'h1 的 password + apiKey 全部 type 都该删');

    // 直删表：h1 行消失，h2 行保持
    expect(await db.query('hosts', where: "id = 'h1'"), isEmpty);
    expect(await count('hosts'), 1);
    expect(
        (await db.query('conversations', columns: ['id'])).map((r) => r['id']),
        ['conv2']);
    expect(
        (await db.query('chat_sessions', columns: ['id'])).map((r) => r['id']),
        ['cs2']);
    expect(
        (await db.query('change_records', columns: ['id'])).map((r) => r['id']),
        ['cr2']);
    expect(
        (await db.query('audit_logs', columns: ['hostId']))
            .map((r) => r['hostId']),
        ['h2']);
    expect(
        (await db.query('command_history', columns: ['hostId']))
            .map((r) => r['hostId']),
        ['h2']);
    expect(
        (await db.query('host_profiles', columns: ['hostId']))
            .map((r) => r['hostId']),
        ['h2']);
    expect(
        (await db.query('change_plans', columns: ['id'])).map((r) => r['id']),
        ['plan2']);
    expect(
        (await db.query('managed_jobs', columns: ['id'])).map((r) => r['id']),
        ['job2']);

    // checkpoint 级联：cp1 和它的 entry 都没了，cp2 还在
    expect(
        (await db.query('task_checkpoints', columns: ['id']))
            .map((r) => r['id']),
        ['cp2']);
    expect(
        (await db.query('checkpoint_entries', columns: ['id']))
            .map((r) => r['id']),
        ['e2']);

    // 定时 runbook
    final sched1 =
        (await db.query('runbook_schedules', where: "id = 'sched1'")).single;
    expect(sched1['hostIds'], '["h2"]', reason: '共享计划只剔除被删主机，保留其它主机');
    expect(await db.query('runbook_schedules', where: "id = 'sched2'"), isEmpty,
        reason: '只有该主机的计划随主机删');
    expect(
        (await db.query('runbook_runs', columns: ['id'])).map((r) => r['id']),
        ['run1']);

    // 草案按来源会话清
    expect((await db.query('host_drafts', columns: ['id'])).map((r) => r['id']),
        ['hd2']);
    expect(
        (await db.query('runbook_drafts', columns: ['id'])).map((r) => r['id']),
        ['rd2']);

    // 知识规范：只删 host scope 的 h1 行
    expect(
        (await db.query('knowledge_rules', columns: ['id']))
            .map((r) => r['id'])
            .toSet(),
        {'kr-host2', 'kr-group', 'kr-global'});

    // 记忆
    expect(
        (await db.query('host_memories', columns: ['id']))
            .map((r) => r['id'])
            .toSet(),
        {'hm-host2', 'hm-group1', 'hm-global1'});
    final sharedMem = await db.query('host_memories',
        where: "id IN ('hm-group1','hm-global1')", columns: ['hostId']);
    expect(sharedMem.every((r) => r['hostId'] == null), isTrue,
        reason: 'group/global 只清 hostId 溯源字段，条目本身保留');

    // settings
    expect(
        (await db.query('settings', columns: ['key']))
            .map((r) => r['key'])
            .toSet(),
        {'agentGoal:h2', 'otherSetting'});
    expect(SettingsDao.getCached('agentGoal:h1'), isNull);

    // 凭据：h1 全 type 清掉；h2 / app:setting 保留
    final leftKeys =
        (await const FlutterSecureStorage().readAll()).keys.toSet();
    expect(leftKeys, {'cred:h2:apiKey', 'app:setting'});

    // 缓存也要刷新（删完不能从内存里再读到旧主机/旧会话/旧记忆）
    expect(HostsDao.getCachedById('h1'), isNull);
    expect(ConversationsDao.getCachedById('conv1'), isNull);
    expect(HostMemoriesDao.getCachedById('hm-host1'), isNull);
    expect(ConversationsDao.getCachedById('conv2'), isNotNull);
  });

  test(
      'LocalDataClearService.clearAll：清 24 张业务表 + 全部 cred: 凭据，保留 migration_meta',
      () async {
    final db = DbInit.db;
    final now = DateTime.now().millisecondsSinceEpoch;

    await db.insert('hosts', {
      'id': 'h1',
      'name': 'web-1',
      'host': '10.0.0.1',
      'port': 22,
      'username': 'root',
      'authType': 'password',
      'createdAt': now,
    });
    await db.insert('ai_models', {
      'id': 'm1',
      'provider': 'openai',
      'name': 'm',
      'apiKey': '',
      'baseUrl': '',
      'modelName': 'gpt',
      'temperature': 0.3,
      'maxTokens': 1,
      'contextWindow': 0,
    });
    await db.insert('ai_endpoints', {
      'id': 'ep1',
      'providerId': 'p1',
      'name': 'ep',
      'baseUrl': 'http://x',
      'createdAt': now,
    });
    await db.insert('chat_sessions', {
      'id': 'cs1',
      'createdAt': now,
      'updatedAt': now,
    });
    await db.insert('snippets', {
      'id': 'sn1',
      'name': 'n',
      'command': 'ls',
      'createdAt': now,
    });
    await db.insert('conversations', {
      'id': 'conv1',
      'hostId': 'h1',
      'title': 't',
      'createdAt': now,
      'updatedAt': now,
    });
    await db.insert('change_records', {
      'id': 'cr1',
      'hostId': 'h1',
      'command': 'ls',
      'type': 'other',
      'timestamp': now,
      'success': 1,
    });
    await db.insert('runbooks', {
      'id': 'rb1',
      'name': 'n',
      'icon': 'x',
      'type': 'agent',
      'category': 'custom',
      'content': 'c',
      'createdAt': now,
      'updatedAt': now,
    });
    await db.insert('settings', {'key': 'k', 'value': '1'});
    await db.insert('audit_logs', {
      'timestamp': now,
      'hostId': 'h1',
      'command': 'ls',
      'safetyLevel': 'safe',
      'executed': 1,
    });
    await db.insert('command_history', {
      'command': 'ls',
      'hostId': 'h1',
      'usedAt': now,
      'useCount': 1,
    });
    await db.insert('credentials_fallback', {'key': 'x', 'value': 'y'});
    await db.insert('host_memories', {
      'id': 'hm1',
      'scope': 'host',
      'scopeId': 'h1',
      'hostId': 'h1',
      'kind': 'fact',
      'memKey': 'k',
      'content': 'c',
      'source': 'user',
      'validFrom': now,
      'createdAt': now,
      'updatedAt': now,
    });
    await db.insert('host_drafts', {
      'id': 'hd1',
      'name': 'n',
      'host': 'x',
      'username': 'u',
      'createdAt': now,
    });
    await db.insert('runbook_drafts', {
      'id': 'rd1',
      'name': 'n',
      'content': 'c',
      'createdAt': now,
    });
    await db.insert('change_plans', {
      'id': 'plan1',
      'taskId': 't1',
      'hostId': 'h1',
      'targetType': 'command',
      'target': 'ls',
      'riskLevel': 'info',
      'status': 'pending',
      'createdAt': now,
    });
    await db.insert('task_checkpoints', {
      'id': 'cp1',
      'taskId': 't1',
      'hostId': 'h1',
      'status': 'committed',
      'createdAt': now,
    });
    await db.insert('checkpoint_entries', {
      'id': 'e1',
      'checkpointId': 'cp1',
      'kind': 'file',
      'target': '/a',
      'sequence': 1,
      'createdAt': now,
    });
    await db.insert('host_profiles', {
      'hostId': 'h1',
      'collectedAt': now,
      'summaryJson': '{}',
    });
    await db.insert('managed_jobs', {
      'id': 'job1',
      'hostId': 'h1',
      'command': 'sleep 1',
      'status': 'running',
      'startedAt': now,
    });
    await db.insert('runbook_schedules', {
      'id': 'sched1',
      'runbookId': 'rb1',
      'hostIds': '["h1"]',
      'permissionMode': 'ask',
      'createdAt': now,
    });
    await db.insert('runbook_runs', {
      'id': 'run1',
      'scheduleId': 'sched1',
      'runbookId': 'rb1',
      'startedAt': now,
      'status': 'success',
    });
    await db.insert('knowledge_rules', {
      'id': 'kr1',
      'title': 't',
      'content': 'c',
      'createdAt': now,
      'updatedAt': now,
    });
    await db.insert('ssh_host_keys', {
      'route_key': 'r',
      'alias': 'a',
      'key_type': 'ed25519',
      'fingerprint_sha256': 'f',
      'first_seen_at': now,
      'last_seen_at': now,
      'status': 'trusted',
      'source': 'manual',
      'confirmed_by': 'user',
    });
    await db.insert('migration_meta', {'key': 'hive_migrated', 'value': '1'});

    await HostDeletionService.reloadAllCaches();

    final tables = (await db
            .rawQuery("SELECT name FROM sqlite_master WHERE type = 'table' "
                "AND name NOT LIKE 'sqlite_%'"))
        .map((r) => r['name'] as String)
        .toSet();
    expect(tables, {...LocalDataClearService.clearingTables, 'migration_meta'},
        reason: 'clearAll 的清单必须覆盖除 migration_meta 外的所有表');
    expect(LocalDataClearService.clearingTables, hasLength(24));

    final warnings = await LocalDataClearService.clearAll();
    expect(warnings, isEmpty);

    for (final t in LocalDataClearService.clearingTables) {
      expect(await count(t), 0, reason: '表 $t 没被清空');
    }
    expect(await count('migration_meta'), 1, reason: '迁移标记必须保留，否则下次启动会重跑迁移');
    expect(
        (await db.rawQuery('SELECT value FROM migration_meta')).single['value'],
        '1');

    // 凭据：全部 cred: 命名空间清空，不碰其它安全存储键
    final leftKeys =
        (await const FlutterSecureStorage().readAll()).keys.toSet();
    expect(leftKeys, {'app:setting'},
        reason: 'deleteAllCredentialEntries 只清 cred: 前缀');
    expect(await count('credentials_fallback'), 0);

    // 内存缓存也清空
    expect(HostsDao.cached, isEmpty);
    expect(HostsDao.getCachedById('h1'), isNull);
    expect(ConversationsDao.getCachedById('conv1'), isNull);
    expect(SettingsDao.getCached('k'), isNull);
    expect(KnowledgeRulesDao.cached, isEmpty);
  });
}
