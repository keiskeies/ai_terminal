import '../core/db_init.dart';
import '../core/credentials_store.dart';
import '../models/runbook_schedule.dart'
    show decodeStringList, encodeStringList;
import '../providers/agent_provider.dart';
import 'agent_logger.dart';
import 'conversation_service.dart';
import 'daos.dart';

/// 删除一台主机后，调用方需要知道的结果。
///
/// 数据库级联在一个事务里完成（失败即回滚并向上抛）；凭据删除失败不抛，
/// 而是进 warnings —— 那时资料已删，必须让 UI 能提示用户还有凭据残留。
class HostDeletionResult {
  const HostDeletionResult({
    required this.hostDeleted,
    required this.credentialsDeleted,
    required this.deletedRows,
    required this.warnings,
  });

  final bool hostDeleted;
  final int credentialsDeleted;
  final int deletedRows;
  final List<String> warnings;

  bool get hasWarnings => warnings.isNotEmpty;
}

/// 删除主机 = 一个事务里清掉所有按 hostId 归属的行 + 清掉该机全部凭据。
///
/// 为什么需要这个类：此前 deleteHost 只先删 hosts 行，再删 host_memories，
/// 留下会话 / 变更记录 / 审计 / 计划 / checkpoint / 定时 runbook 等大量
/// 按 hostId 挂着的孤儿数据（以及未落盘的 5 秒延迟草稿会把旧会话写回）。
/// 而且凭据删除写在 UI 里、各自调一次，失败就无法回滚或提示。
class HostDeletionService {
  HostDeletionService._();

  /// 按 hostId 归属、需要随主机一起删除的表（直接 WHERE hostId/scope 匹配）。
  static const List<String> hostScopedTables = [
    'conversations',
    'chat_sessions',
    'change_records',
    'audit_logs',
    'command_history',
    'host_profiles',
    'change_plans',
    'managed_jobs',
  ];

  static Future<HostDeletionResult> deleteHost(String hostId) async {
    // 1) 先停掉会回写旧快照的延迟刷盘（ConversationService 5s Timer、目标写盘链）。
    await ConversationService().suspendForDataClear(hostId: hostId);
    await AgentNotifier.waitForPendingGoalWrites();
    await ConversationsDao.waitForPendingWrites();

    final deletedConvRows = await DbInit.db.query(
      'conversations',
      columns: ['id'],
      where: 'hostId = ?',
      whereArgs: [hostId],
    );
    final convIds = deletedConvRows.map((r) => r['id'] as String).toList();

    final cpRows = await DbInit.db.query(
      'task_checkpoints',
      columns: ['id'],
      where: 'hostId = ?',
      whereArgs: [hostId],
    );
    final cpIds = cpRows.map((r) => r['id'] as String).toList();

    final schedules = await DbInit.db.query('runbook_schedules');
    final scheduleEdits = <String, List<String>>{};
    final scheduleDeletes = <String>[];
    for (final s in schedules) {
      final id = s['id'] as String;
      final hostIds = decodeStringList(s['hostIds'] as String?);
      if (!hostIds.contains(hostId)) continue;
      final remaining = hostIds.where((h) => h != hostId).toList();
      if (remaining.isEmpty) {
        scheduleDeletes.add(id);
      } else {
        scheduleEdits[id] = remaining;
      }
    }

    final deleted = await DbInit.db.transaction<int>((txn) async {
      var n = 0;

      // 2) checkpoint_entries 没有 hostId，必须先按 task_checkpoints 的 id 清。
      if (cpIds.isNotEmpty) {
        final marks = List.filled(cpIds.length, '?').join(',');
        n += await txn.delete(
          'checkpoint_entries',
          where: 'checkpointId IN ($marks)',
          whereArgs: cpIds,
        );
      }
      n += await txn
          .delete('task_checkpoints', where: 'hostId = ?', whereArgs: [hostId]);

      // 3) 定时 runbook：只把该 host 从 hostIds 里剔除；归零才连 runs 一起删。
      for (final entry in scheduleEdits.entries) {
        n += await txn.update(
          'runbook_schedules',
          {'hostIds': encodeStringList(entry.value)},
          where: 'id = ?',
          whereArgs: [entry.key],
        );
      }
      for (final id in scheduleDeletes) {
        n += await txn
            .delete('runbook_runs', where: 'scheduleId = ?', whereArgs: [id]);
        n += await txn
            .delete('runbook_schedules', where: 'id = ?', whereArgs: [id]);
      }

      // 4) 草案没有 hostId，只能按来源会话清（来源任务字段无 taskId 集，略）。
      if (convIds.isNotEmpty) {
        final marks = List.filled(convIds.length, '?').join(',');
        n += await txn.delete(
          'host_drafts',
          where: 'sourceConversationId IN ($marks)',
          whereArgs: convIds,
        );
        n += await txn.delete(
          'runbook_drafts',
          where: 'sourceConversationId IN ($marks)',
          whereArgs: convIds,
        );
      }

      // 5) hostId 直删的表。
      for (final table in hostScopedTables) {
        n += await txn.delete(table, where: 'hostId = ?', whereArgs: [hostId]);
      }

      // knowledge_rules 只有 host 作用域的行属于该主机；group/global 不动。
      n += await txn
          .delete('knowledge_rules', where: 'host_id = ?', whereArgs: [hostId]);

      // host_memories 的语义与 HostMemoriesDao.deleteByHost 完全一致：
      // host 作用域的专属记忆删除；group/global 的 hostId 只是溯源，清空保留。
      n += await txn.delete('host_memories',
          where: 'scope = ? AND scopeId = ?', whereArgs: ['host', hostId]);
      n += await txn.update('host_memories', {'hostId': null},
          where: 'hostId = ? AND scope != ?', whereArgs: [hostId, 'host']);

      // settings 中仅 agentGoal:<hostId> 属于该主机；全局设置不动。
      n += await txn.delete('settings',
          where: 'key = ?', whereArgs: ['agentGoal:$hostId']);

      // 6) 最后删主机本身：事务里任一环节 throw，master 行仍在 → 可重试。
      n += await txn.delete('hosts', where: 'id = ?', whereArgs: [hostId]);

      return n;
    });

    // 7) 凭据删除undo。失败不抛：数据库已删干净，返回 warnings 让 UI 提示残留。
    var credentialsDeleted = 0;
    final warnings = <String>[];
    try {
      credentialsDeleted =
          await CredentialsStore.deleteCredentialsForHost(hostId);
    } catch (e) {
      warnings.add('凭据清理失败: $e');
      agentLogger.warn('HostDeletion', '删除主机 $hostId 的凭据失败，需手动清理: $e');
    }

    // 8) 刷新内存缓存（只 loadCache，不调 reloadCaches 以免顺带触发台账裁剪）。
    await _reloadHostCaches();

    return HostDeletionResult(
      hostDeleted: true,
      credentialsDeleted: credentialsDeleted,
      deletedRows: deleted,
      warnings: warnings,
    );
  }

  /// 主机删除 / 本地数据全清后，把所有带内存缓存的 DAO 重读一次。
  ///
  /// 不调 DbInit.reloadCaches()：它还会顺带跑 purgeLegacySecrets + pruneExpired
  /// （后者会导出/裁剪变更台账），删除主机不该有那个副作用。
  static Future<void> reloadAllCaches() async {
    await Future.wait([
      HostsDao.loadCache(),
      AIModelsDao.loadCache(),
      AIEndpointsDao.loadCache(),
      ChatSessionsDao.loadCache(),
      SnippetsDao.loadCache(),
      ConversationsDao.loadCache(),
      ChangePlansDao.loadCache(),
      HostProfilesDao.loadCache(),
      TaskCheckpointsDao.loadCache(),
      ManagedJobsDao.loadCache(),
      RunbookSchedulesDao.loadCache(),
      RunbooksDao.loadCache(),
      KnowledgeRulesDao.loadCache(),
      HostMemoriesDao.loadCache(),
      HostDraftsDao.loadCache(),
      RunbookDraftsDao.loadCache(),
      SettingsDao.loadCache(),
      AuditLogsDao.loadCache(),
      CommandHistoryDao.loadCache(),
    ]);
  }

  static Future<void> _reloadHostCaches() => reloadAllCaches();
}

/// 清空本机数据：全部业务表 + 全部 cred: 凭据，只保留 migration_meta。
///
/// 之前 settings_inline_panel._performClear 只清 6 张表，且逐条按
/// endpoint id 删 apiKey —— 会漏掉其它 type 的凭据和十多个业务表。
class LocalDataClearService {
  LocalDataClearService._();

  /// 所有业务表（不含 migration_meta；ssh_host_keys 也一并清）。
  static const List<String> clearingTables = [
    'hosts',
    'ai_models',
    'ai_endpoints',
    'chat_sessions',
    'snippets',
    'conversations',
    'change_records',
    'runbooks',
    'settings',
    'audit_logs',
    'command_history',
    'credentials_fallback',
    'host_memories',
    'host_drafts',
    'runbook_drafts',
    'change_plans',
    'task_checkpoints',
    'checkpoint_entries',
    'host_profiles',
    'managed_jobs',
    'runbook_schedules',
    'runbook_runs',
    'knowledge_rules',
    'ssh_host_keys',
  ];

  /// 清表完成后返回警告；warnings 非空表示凭据没清干净或某表失败。
  ///
  /// 事务失败直接抛（数据库回滚 → 调用方显示失败，不会假报成功）。
  /// 凭据失败不抛但返回 warnings，UI 应显示 partial 失败。
  static Future<List<String>> clearAll() async {
    await ConversationService().suspendForDataClear();
    await AgentNotifier.waitForPendingGoalWrites();
    await ConversationsDao.waitForPendingWrites();

    await DbInit.db.transaction((txn) async {
      for (final table in clearingTables) {
        await txn.delete(table);
      }
    });

    final warnings = <String>[];
    try {
      await CredentialsStore.deleteAllCredentialEntries();
    } catch (e) {
      warnings.add('凭据清理失败: $e');
      agentLogger.warn('LocalDataClear', '清空本机数据时凭据删除失败: $e');
    }

    await HostDeletionService.reloadAllCaches();
    return warnings;
  }
}
