import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:sqflite/sqflite.dart';
import 'package:path/path.dart' as p;
import '../core/db_init.dart';
import '../core/secret_redactor.dart';
import '../models/host_config.dart';
import '../models/ai_model_config.dart';
import '../models/ai_endpoint.dart';
import '../models/chat_session.dart';
import '../models/command_snippet.dart';
import '../models/conversation.dart';
import '../models/agent_event.dart';
import '../models/operation_report.dart';
import '../models/plan_step.dart';
import '../models/host_execution_result.dart';
import '../models/change_record.dart';
import '../models/command_history_entry.dart';
import '../models/runbook.dart';
import '../models/knowledge_rule.dart';
import '../models/task_checkpoint.dart';
import '../models/change_plan.dart';
import '../models/host_profile.dart';
import '../models/managed_job.dart';
import '../models/runbook_schedule.dart';
import '../models/agent_permission_mode.dart';
import '../models/host_memory.dart';
import '../models/host_draft.dart';
import '../models/runbook_draft.dart';
import 'host_memory_rules.dart';
import 'agent_logger.dart';

// ═══════════════════════════════════════════════════════════
// HostsDao
// ═══════════════════════════════════════════════════════════
class HostsDao {
  // 内存缓存：启动时加载，sync 读路径使用（如 MultiHostExecutor）
  static List<HostConfig> _cache = [];

  /// 测试注入口：与其余 DAO 同口径。记忆的 host→group→global 作用域合并要
  /// 靠主机的 group 才能验证，而 DbInit 在单测里不可用。
  static Database? databaseOverride;
  static Database get _db => databaseOverride ?? DbInit.db;

  static Future<void> loadCache() async {
    _cache = await getAll();
  }

  /// 同步获取缓存中所有主机
  static List<HostConfig> get cached => _cache;

  /// 同步按 id 查找（从缓存）
  static HostConfig? getCachedById(String id) {
    for (final h in _cache) {
      if (h.id == id) return h;
    }
    return null;
  }

  static Future<List<HostConfig>> getAll() async {
    final rows = await _db.query('hosts', orderBy: 'createdAt ASC');
    return rows.map(_fromRow).toList();
  }

  static Future<HostConfig?> getById(String id) async {
    final rows = await _db
        .query('hosts', where: 'id = ?', whereArgs: [id], limit: 1);
    return rows.isEmpty ? null : _fromRow(rows.first);
  }

  static Future<void> upsert(HostConfig h) async {
    final idx = _cache.indexWhere((e) => e.id == h.id);
    if (idx >= 0) {
      _cache[idx] = h;
    } else {
      _cache.add(h);
    }
    await _db.insert('hosts', _toRow(h),
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  static Future<void> delete(String id) async {
    _cache.removeWhere((e) => e.id == id);
    await _db.delete('hosts', where: 'id = ?', whereArgs: [id]);
  }

  /// 清空所有主机（同步清缓存 + 异步清表）
  static Future<void> clearAll() async {
    _cache = [];
    await _db.delete('hosts');
  }

  static Map<String, dynamic> _toRow(HostConfig h) => {
        'id': h.id,
        'name': h.name,
        'host': h.host,
        'port': h.port,
        'username': h.username,
        'authType': h.authType,
        'group': h.group,
        'tagColor': h.tagColor,
        'jumpHost': h.jumpHost,
        'jumpPort': h.jumpPort,
        'jumpUsername': h.jumpUsername,
        'jumpAuthType': h.jumpAuthType,
        'timeout': h.timeout,
        'encoding': h.encoding,
        'createdAt': h.createdAt.millisecondsSinceEpoch,
        'lastConnectedAt': h.lastConnectedAt?.millisecondsSinceEpoch,
        'lastStatus': h.lastStatus,
      };

  static HostConfig _fromRow(Map<String, dynamic> r) {
    final h = HostConfig()
      ..id = r['id'] as String
      ..name = r['name'] as String
      ..host = r['host'] as String
      ..port = r['port'] as int
      ..username = r['username'] as String
      ..authType = r['authType'] as String
      ..group = r['group'] as String? ?? '默认'
      ..tagColor = r['tagColor'] as String?
      ..jumpHost = r['jumpHost'] as String?
      ..jumpPort = r['jumpPort'] as int? ?? 22
      ..jumpUsername = r['jumpUsername'] as String?
      ..jumpAuthType = r['jumpAuthType'] as String?
      ..timeout = r['timeout'] as int? ?? 30
      ..encoding = r['encoding'] as String? ?? 'utf-8'
      ..createdAt = DateTime.fromMillisecondsSinceEpoch(r['createdAt'] as int)
      ..lastConnectedAt = r['lastConnectedAt'] != null
          ? DateTime.fromMillisecondsSinceEpoch(r['lastConnectedAt'] as int)
          : null
      ..lastStatus = r['lastStatus'] as String?;
    return h;
  }
}

// ═══════════════════════════════════════════════════════════
// AIModelsDao
// ═══════════════════════════════════════════════════════════
class AIModelsDao {
  // 内存缓存：启动时加载，sync 读路径使用
  static List<AIModelConfig> _cache = [];

  static Future<void> loadCache() async {
    _cache = await getAll();
  }

  /// 同步获取缓存中所有模型
  static List<AIModelConfig> get cached => _cache;

  /// 同步按 id 查找（从缓存）
  static AIModelConfig? getCachedById(String id) {
    for (final m in _cache) {
      if (m.id == id) return m;
    }
    return null;
  }

  static Future<List<AIModelConfig>> getAll() async {
    final rows = await DbInit.db.query('ai_models', orderBy: 'name ASC');
    return rows.map(_fromRow).toList();
  }

  static Future<AIModelConfig?> getById(String id) async {
    final rows = await DbInit.db
        .query('ai_models', where: 'id = ?', whereArgs: [id], limit: 1);
    return rows.isEmpty ? null : _fromRow(rows.first);
  }

  static Future<void> upsert(AIModelConfig m) async {
    final idx = _cache.indexWhere((e) => e.id == m.id);
    if (idx >= 0) {
      _cache[idx] = m;
    } else {
      _cache.add(m);
    }
    await DbInit.db.insert('ai_models', _toRow(m),
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  static Future<void> delete(String id) async {
    _cache.removeWhere((e) => e.id == id);
    await DbInit.db.delete('ai_models', where: 'id = ?', whereArgs: [id]);
  }

  /// 清空所有模型（同步清缓存 + 异步清表）
  static Future<void> clearAll() async {
    _cache = [];
    await DbInit.db.delete('ai_models');
  }

  /// 旧数据的默认模型 id（仅迁移时用于初始化当前选择），新配置不再有默认模型
  static Future<String?> getLegacyDefaultId() async {
    final rows = await DbInit.db
        .query('ai_models', columns: ['id'], where: 'isDefault = 1', limit: 1);
    return rows.isEmpty ? null : rows.first['id'] as String?;
  }

  static Map<String, dynamic> _toRow(AIModelConfig m) => {
        'id': m.id,
        'provider': m.provider,
        'name': m.name,
        'apiKey': m.apiKey,
        'baseUrl': m.baseUrl,
        'modelName': m.modelName,
        'temperature': m.temperature,
        'maxTokens': m.maxTokens,
        'contextWindow': m.contextWindow,
        'fallbackModelId': m.fallbackModelId,
        'supportsFunctionCalling': m.supportsFunctionCalling ? 1 : 0,
      };

  static AIModelConfig _fromRow(Map<String, dynamic> r) {
    final m = AIModelConfig()
      ..id = r['id'] as String
      ..provider = r['provider'] as String
      ..name = r['name'] as String
      ..apiKey = r['apiKey'] as String
      ..baseUrl = r['baseUrl'] as String
      ..modelName = r['modelName'] as String
      ..temperature = (r['temperature'] as num?)?.toDouble() ?? 0.3
      ..maxTokens = r['maxTokens'] as int? ?? 4096
      ..contextWindow = r['contextWindow'] as int? ?? 0
      ..fallbackModelId = r['fallbackModelId'] as String?
      ..supportsFunctionCalling = (r['supportsFunctionCalling'] as int?) == 1;
    return m;
  }
}

// ═══════════════════════════════════════════════════════════
// AIEndpointsDao
// ═══════════════════════════════════════════════════════════

/// 端点及其模型目录。API Key 不落此表，由 CredentialsStore 按端点 id 保存。
class AIEndpointsDao {
  static List<AIEndpoint> _cache = [];

  static Future<void> loadCache() async {
    _cache = await getAll();
  }

  /// 用已注入 API Key 的内存副本替换缓存（不落库）。
  /// 供无 ref 的同步路径（如 Agent 的 fallback 解析）使用。
  static void cacheWithRuntimeKeys(List<AIEndpoint> endpoints) {
    _cache = endpoints;
  }

  static List<AIEndpoint> get cached => _cache;

  static AIEndpoint? getCachedById(String id) {
    for (final e in _cache) {
      if (e.id == id) return e;
    }
    return null;
  }

  static Future<List<AIEndpoint>> getAll() async {
    final rows =
        await DbInit.db.query('ai_endpoints', orderBy: 'createdAt ASC');
    return rows.map(_fromRow).toList();
  }

  static Future<void> upsert(AIEndpoint endpoint) async {
    final idx = _cache.indexWhere((e) => e.id == endpoint.id);
    if (idx >= 0) {
      _cache[idx] = endpoint;
    } else {
      _cache.add(endpoint);
    }
    await DbInit.db.insert('ai_endpoints', _toRow(endpoint),
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  static Future<void> delete(String id) async {
    _cache.removeWhere((e) => e.id == id);
    await DbInit.db.delete('ai_endpoints', where: 'id = ?', whereArgs: [id]);
  }

  static Future<void> clearAll() async {
    _cache = [];
    await DbInit.db.delete('ai_endpoints');
  }

  static Map<String, dynamic> _toRow(AIEndpoint e) => {
        'id': e.id,
        'providerId': e.providerId,
        'name': e.name,
        'baseUrl': e.baseUrl,
        'protocol': e.protocol,
        'models': jsonEncode(e.models.map((m) => m.toJson()).toList()),
        'createdAt': e.createdAt,
      };

  static AIEndpoint _fromRow(Map<String, dynamic> r) {
    List<AIEndpointModel> models = const [];
    final raw = r['models'] as String?;
    if (raw != null && raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          models = decoded
              .whereType<Map>()
              .map(
                  (m) => AIEndpointModel.fromJson(Map<String, dynamic>.from(m)))
              .toList();
        }
      } catch (e) {
        debugPrint('[AIEndpointsDao] 模型目录 JSON 解析失败 (id=${r['id']}): $e');
      }
    }
    return AIEndpoint(
      id: r['id'] as String,
      providerId: r['providerId'] as String? ?? 'custom',
      name: r['name'] as String? ?? '',
      baseUrl: r['baseUrl'] as String? ?? '',
      protocol: r['protocol'] as String? ?? 'openai',
      models: models,
      createdAt: r['createdAt'] as int? ?? 0,
    );
  }
}

// ═══════════════════════════════════════════════════════════
// ChatSessionsDao
// ═══════════════════════════════════════════════════════════
class ChatSessionsDao {
  // 内存缓存：启动时加载，sync 读路径使用
  static final Map<String, ChatSession> _cache = {};

  static Future<void> loadCache() async {
    _cache.clear();
    final all = await getAll();
    for (final s in all) {
      _cache[s.id] = s;
    }
  }

  /// 同步获取所有缓存的会话
  static List<ChatSession> get cached => _cache.values.toList();

  /// 同步按 id 查找（从缓存）
  static ChatSession? getCachedById(String id) => _cache[id];

  static Future<List<ChatSession>> getAll() async {
    final rows =
        await DbInit.db.query('chat_sessions', orderBy: 'updatedAt DESC');
    return rows.map(_fromRow).toList();
  }

  static Future<ChatSession?> getById(String id) async {
    final rows = await DbInit.db
        .query('chat_sessions', where: 'id = ?', whereArgs: [id], limit: 1);
    return rows.isEmpty ? null : _fromRow(rows.first);
  }

  static Future<void> upsert(ChatSession s) async {
    _cache[s.id] = s;
    await DbInit.db.insert('chat_sessions', _toRow(s),
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  static Future<void> delete(String id) async {
    _cache.remove(id);
    await DbInit.db.delete('chat_sessions', where: 'id = ?', whereArgs: [id]);
  }

  /// 清空所有聊天会话（同步清缓存 + 异步清表）
  static Future<void> clearAll() async {
    _cache.clear();
    await DbInit.db.delete('chat_sessions');
  }

  static Map<String, dynamic> _toRow(ChatSession s) => {
        'id': s.id,
        'hostId': s.hostId,
        'messages': jsonEncode(s.messages.map(_chatMsgToJson).toList()),
        'createdAt': s.createdAt.millisecondsSinceEpoch,
        'updatedAt': s.updatedAt.millisecondsSinceEpoch,
      };

  static ChatSession _fromRow(Map<String, dynamic> r) {
    final s = ChatSession()
      ..id = r['id'] as String
      ..hostId = r['hostId'] as String?
      ..messages = (jsonDecode(r['messages'] as String) as List)
          .map((e) => _chatMsgFromJson(e as Map<String, dynamic>))
          .toList()
      ..createdAt = DateTime.fromMillisecondsSinceEpoch(r['createdAt'] as int)
      ..updatedAt = DateTime.fromMillisecondsSinceEpoch(r['updatedAt'] as int);
    return s;
  }

  static Map<String, dynamic> _chatMsgToJson(ChatMessage m) => {
        'role': m.role,
        'content': m.content,
        'timestamp': m.timestamp.toIso8601String(),
        'commandBlocks': m.commandBlocks
            ?.map((b) => {
                  'command': b.command,
                  'description': b.description,
                  'dangerous': b.dangerous,
                  'safetyLevel': b.safetyLevel,
                  'output': b.output,
                })
            .toList(),
      };

  static ChatMessage _chatMsgFromJson(Map<String, dynamic> j) {
    final m = ChatMessage()
      ..role = j['role'] as String
      ..content = j['content'] as String
      ..timestamp = DateTime.parse(j['timestamp'] as String);
    final cbs = j['commandBlocks'];
    if (cbs is List) {
      m.commandBlocks = cbs.map((b) {
        final bm = b as Map<String, dynamic>;
        return CommandBlock()
          ..command = bm['command'] as String
          ..description = bm['description'] as String?
          ..dangerous = bm['dangerous'] as bool? ?? false
          ..safetyLevel = bm['safetyLevel'] as String? ?? 'safe'
          ..output = bm['output'] as String?;
      }).toList();
    }
    return m;
  }
}

// ═══════════════════════════════════════════════════════════
// SnippetsDao
// ═══════════════════════════════════════════════════════════
class SnippetsDao {
  // 内存缓存：启动时加载，sync 读路径使用
  static List<CommandSnippet> _cache = [];

  static Future<void> loadCache() async {
    _cache = await getAll();
  }

  /// 同步获取缓存中所有片段
  static List<CommandSnippet> get cached => _cache;

  /// 同步按 id 查找（从缓存）
  static CommandSnippet? getCachedById(String id) {
    for (final s in _cache) {
      if (s.id == id) return s;
    }
    return null;
  }

  static Future<List<CommandSnippet>> getAll() async {
    final rows = await DbInit.db.query('snippets', orderBy: 'createdAt DESC');
    return rows.map(_fromRow).toList();
  }

  static Future<void> upsert(CommandSnippet s) async {
    final idx = _cache.indexWhere((e) => e.id == s.id);
    if (idx >= 0) {
      _cache[idx] = s;
    } else {
      _cache.add(s);
    }
    // 与 SettingsDao / KnowledgeRulesDao 同口径：DbInit 未初始化时只写缓存。
    if (!DbInit.isInitialized) {
      debugPrint('[SnippetsDao] WARN: DbInit 未初始化，upsert(${s.id}) 仅写缓存');
      return;
    }
    await DbInit.db.insert('snippets', _toRow(s),
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  static Future<void> delete(String id) async {
    _cache.removeWhere((e) => e.id == id);
    await DbInit.db.delete('snippets', where: 'id = ?', whereArgs: [id]);
  }

  /// 清空所有片段（同步清缓存 + 异步清表）
  static Future<void> clearAll() async {
    _cache = [];
    await DbInit.db.delete('snippets');
  }

  static Map<String, dynamic> _toRow(CommandSnippet s) => {
        'id': s.id,
        'name': s.name,
        'command': s.command,
        'description': s.description,
        'variables': jsonEncode(s.variables),
        'createdAt': s.createdAt.millisecondsSinceEpoch,
      };

  static CommandSnippet _fromRow(Map<String, dynamic> r) {
    final s = CommandSnippet()
      ..id = r['id'] as String
      ..name = r['name'] as String
      ..command = r['command'] as String
      ..description = r['description'] as String?
      ..variables = (jsonDecode(r['variables'] as String) as List)
          .map((e) => e as String)
          .toList()
      ..createdAt = DateTime.fromMillisecondsSinceEpoch(r['createdAt'] as int);
    return s;
  }
}

// ═══════════════════════════════════════════════════════════
// ConversationsDao
// ═══════════════════════════════════════════════════════════
class ConversationsDao {
  // 内存缓存：key = conversationId，启动时加载
  // ConversationService 的 sync 方法（getActiveSession 等）依赖此缓存
  static final Map<String, Conversation> _cache = {};

  /// active 会话的二级索引缓存：避免每次 tab 切换都线性扫全部会话
  static String? _activeHostKey;
  static Conversation? _activeConversation;

  static void _invalidateActiveCache() {
    _activeHostKey = null;
    _activeConversation = null;
  }

  /// 启动时只加载「最近窗口」的会话，不再全表读整段 messages JSON。
  ///
  /// 窗口推导：会话行带完整消息/事件/日志 JSON（单条可达数十 KB），全表加载
  /// 会让启动内存与 JSON 解析随历史线性增长。历史列表 UI（会议记录弹窗）没有
  /// 分页且同步读缓存（getCachedByHost），所以窗口太大会拖慢启动、太小会让
  /// 旧会话从列表里消失。取 200：与审计缓存最近的量级（1000）相比单行更重，
  /// 但仍足以覆盖常见的近期使用；更旧会话可按 id 走 async getById 读库。
  /// 另加载「每个 host 的 active 行」：getActiveSession 是同步 API，active
  /// 恢复失败会让下一次 createSession 在 DB 留下多个 active 行。
  static const int cacheWindow = 200;

  static Future<void> loadCache() async {
    // 先等已排队写入落盘，避免重载清链后旧快照又写回（调用方通常是启动）。
    await waitForPendingWrites();
    _cache.clear();
    _deletedConversations.clear();
    _deleteChains.clear();
    _activeIntents.clear();
    _hostWriteChains.clear();
    final windowRows = await _db.query(
      'conversations',
      orderBy: 'updatedAt DESC, id DESC',
      limit: cacheWindow,
    );
    final activeRows = await _db.query(
      'conversations',
      where: 'isActive = 1',
    );
    final seen = <String>{};
    for (final r in [...windowRows, ...activeRows]) {
      final c = _fromRow(r);
      if (!seen.add(c.id)) continue;
      _cache[c.id] = c;
      if (c.isActive) {
        _activeIntents[c.hostId] = (id: c.id, token: Object());
      }
    }
    _invalidateActiveCache();
  }

  /// 同步获取所有缓存的会话
  static List<Conversation> get cached => _cache.values.toList();

  /// 同步按 id 获取（从缓存）
  static Conversation? getCachedById(String id) => _cache[id];

  /// 同步获取指定 hostId 的 active 会话（从缓存）
  static Conversation? getCachedActiveByHost(String hostId) {
    final cached = _activeConversation;
    if (_activeHostKey == hostId &&
        cached != null &&
        cached.isActive &&
        identical(_cache[cached.id], cached)) {
      return cached;
    }
    for (final c in _cache.values) {
      if (c.hostId == hostId && c.isActive) {
        _activeHostKey = hostId;
        _activeConversation = c;
        return c;
      }
    }
    _activeHostKey = hostId;
    _activeConversation = null;
    return null;
  }

  /// 同步获取指定 hostId 的所有会话（从缓存）
  static List<Conversation> getCachedByHost(String hostId) {
    return _cache.values.where((c) => c.hostId == hostId).toList()
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
  }

  static Future<Conversation?> getActiveByHost(String hostId) async {
    final rows = await _db.query('conversations',
        where: 'hostId = ? AND isActive = 1', whereArgs: [hostId], limit: 1);
    return rows.isEmpty ? null : _fromRow(rows.first);
  }

  static Future<Conversation?> getById(String id) async {
    final rows = await _db.query('conversations',
        where: 'id = ?', whereArgs: [id], limit: 1);
    return rows.isEmpty ? null : _fromRow(rows.first);
  }

  /// 每会话一条写入链：序列化移到后台 isolate 后，两次 upsert 的编码耗时
  /// 不再与调用顺序一致，必须串行化保证"后调用的快照最后落盘"，
  /// 否则旧快照可能覆盖新快照。
  static final Map<String, Future<void>> _upsertChains = {};

  /// 最新 active 意图与 host 级写链：整会话 upsert 会覆盖 isActive 快照，
  /// 因此 active transaction 必须与同 host 的 insert 串行；延迟编码的旧快照
  /// 落盘前也必须按最新意图重写 isActive，不能复活旧的 active 会话。
  static final Map<String, ({String id, Object token})> _activeIntents = {};
  static final Map<String, Future<void>> _hostWriteChains = {};

  static Future<void> _enqueueHostWrite(
      String hostId, Future<void> Function() write) {
    final previous = _hostWriteChains[hostId] ?? Future<void>.value();
    final completer = Completer<void>();
    final chain = completer.future;
    _hostWriteChains[hostId] = chain;
    chain.catchError((Object _) {});
    previous.catchError((Object _) {}).then((_) async {
      try {
        await write();
        completer.complete();
      } catch (e, st) {
        completer.completeError(e, st);
      } finally {
        if (identical(_hostWriteChains[hostId], chain)) {
          _hostWriteChains.remove(hostId);
        }
      }
    });
    return chain;
  }

  /// 等待所有已排队的会话写入/删除落盘。
  /// 队列执行中可能追加新的 host 写链（upsert 内部再排队），因此循环复查，
  /// 直到三张链表都清空；关库前不等待会让最后一批消息写进已关闭的库。
  static Future<void> waitForPendingWrites({int maxRounds = 50}) async {
    for (var round = 0; round < maxRounds; round++) {
      if (_upsertChains.isEmpty &&
          _hostWriteChains.isEmpty &&
          _deleteChains.isEmpty) {
        return;
      }
      final pending = <Future<void>>[
        ..._upsertChains.values,
        ..._hostWriteChains.values,
        ..._deleteChains.values,
      ];
      // 失败已在各自调用方处理/上报，这里只负责等到链结束。
      await Future.wait(pending.map((f) => f.catchError((Object _) {})));
    }
    debugPrint('[ConversationsDao] waitForPendingWrites 超过 $maxRounds 轮仍未清空');
  }

  /// 删除墓碑：delete 调用后，所有已排队或后续到达的旧快照 upsert 都必须失败，
  /// 不能等删除完成后又把旧会话重插回数据库。
  static final Set<String> _deletedConversations = {};
  static final Map<String, Future<void>> _deleteChains = {};

  /// 测试可注入内存/受控数据库；生产路径始终使用 DbInit.db。
  @visibleForTesting
  static Database? databaseOverride;

  static Database get _db => databaseOverride ?? DbInit.db;

  /// 只登记进内存缓存，不写库。
  /// 用于空白会话：等它写出第一条内容时再由 upsert 落库。
  static void cacheOnly(Conversation c) {
    _cache[c.id] = c;
    if (c.isActive) {
      _activeIntents[c.hostId] = (id: c.id, token: Object());
    }
    _invalidateActiveCache();
  }

  static Future<void> upsert(Conversation c) async {
    if (_deletedConversations.contains(c.id)) {
      throw StateError('conversation deleted: ${c.id}');
    }
    _cache[c.id] = c;
    _invalidateActiveCache();
    final prev = _upsertChains[c.id] ?? Future<void>.value();
    final completer = Completer<void>();
    _upsertChains[c.id] = completer.future;
    // 链本身吞掉错误继续运转；错误仍通过返回的 future 暴露给调用方（R8）
    completer.future.catchError((Object _) {});
    // 前一次写入失败不阻断后续写入（错误已暴露给该次调用方）
    prev.catchError((Object _) {}).then((_) async {
      try {
        final row = await _encodeRow(c);
        // encode 可能跨 isolate/await；删除可能在此期间登记墓碑。
        if (_deletedConversations.contains(c.id)) {
          throw StateError('conversation deleted: ${c.id}');
        }
        // 整会话快照可能编码于 setActive 之前。真正写盘前按最新 active 意图
        // 归一化，且 insert 与 active transaction 共用 host 写链。
        final activeIntent = _activeIntents[c.hostId];
        if (activeIntent != null) {
          row['isActive'] = activeIntent.id == c.id ? 1 : 0;
        }
        await _enqueueHostWrite(c.hostId, () async {
          await _db.insert('conversations', row,
              conflictAlgorithm: ConflictAlgorithm.replace);
        });
        completer.complete();
      } catch (e, st) {
        completer.completeError(e, st);
      } finally {
        if (identical(_upsertChains[c.id], completer.future)) {
          _upsertChains.remove(c.id);
        }
      }
    });
    return completer.future;
  }

  /// 大会话的 jsonEncode（全部消息+事件+日志）可达数十 ms，放在 UI isolate
  /// 会造成掉帧；超过阈值时移到后台 isolate 编码。isolate 消息拷贝在发送侧
  /// 同步完成，拷贝后 UI 继续修改 conv 不影响 isolate 内的私有副本。
  static Future<Map<String, dynamic>> _encodeRow(Conversation c) async {
    var size = 0;
    for (final m in c.messages) {
      size += m.content.length;
    }
    if (size < 32768) return _toRow(c);
    try {
      return await compute(_toRow, c);
    } catch (_) {
      // isolate 路径失败（如对象图不可发送）时回退内联编码，保证写入不丢
      return _toRow(c);
    }
  }

  /// 设置某个 hostId 下只允许一个 active（同步更新缓存 + 异步写库）。
  /// 与同 host 的整会话 upsert 串行，避免旧快照后落盘覆盖本次选择。
  static Future<void> setActive(String id, String hostId) async {
    final previousIntent = _activeIntents[hostId];
    final token = Object();
    final previousFlags = <String, bool>{
      for (final c in _cache.values)
        if (c.hostId == hostId) c.id: c.isActive,
    };
    // 同步更新缓存与最新意图；延迟编码/排队的 upsert 会读取这份意图。
    for (final c in _cache.values) {
      if (c.hostId == hostId) {
        c.isActive = (c.id == id);
      }
    }
    _activeIntents[hostId] = (id: id, token: token);
    _invalidateActiveCache();
    try {
      await _enqueueHostWrite(
          hostId,
          () => _db.transaction((txn) async {
                await txn.update('conversations', {'isActive': 0},
                    where: 'hostId = ?', whereArgs: [hostId]);
                await txn.update('conversations', {'isActive': 1},
                    where: 'id = ?', whereArgs: [id]);
              }));
    } catch (e) {
      // 仅当前最新意图可回滚缓存；旧 setActive 失败不能覆盖更新的选择。
      if (identical(_activeIntents[hostId]?.token, token)) {
        if (previousIntent != null) {
          _activeIntents[hostId] = previousIntent;
        } else {
          _activeIntents.remove(hostId);
        }
        for (final c in _cache.values) {
          if (c.hostId == hostId) {
            c.isActive = previousFlags[c.id] ?? false;
          }
        }
        _invalidateActiveCache();
      }
      debugPrint('[ConversationsDao] setActive 失败 (hostId=$hostId, '
          'conversationId=$id): $e');
      rethrow;
    }
  }

  static Future<void> delete(String id) async {
    final removed = _cache.remove(id);
    _invalidateActiveCache();

    // 同一会话的重复删除共享同一条链；失败完成后清理链，允许后续重试。
    final existing = _deleteChains[id];
    if (existing != null) return existing;

    // 必须先同步登记墓碑，再等待旧 upsert 链。否则等待期间新 upsert 会排到
    // 删除后面并重插旧快照。
    _deletedConversations.add(id);
    final prev = _upsertChains[id] ?? Future<void>.value();
    final completer = Completer<void>();
    final chain = completer.future;
    _deleteChains[id] = chain;
    chain.catchError((Object _) {});
    prev.catchError((Object _) {}).then((_) async {
      try {
        await _db.delete('conversations', where: 'id = ?', whereArgs: [id]);
        final removedHost = removed?.hostId;
        if (removedHost != null && _activeIntents[removedHost]?.id == id) {
          _activeIntents.remove(removedHost);
        }
        completer.complete();
      } catch (e, st) {
        // DB 删除失败不能留下永久墓碑/失败链：恢复缓存供 UI 恢复，并允许
        // 后续 upsert 或再次 delete。已排队的旧 upsert 已在等待期间被墓碑拦截。
        _deletedConversations.remove(id);
        if (removed != null) _cache[id] = removed;
        _invalidateActiveCache();
        completer.completeError(e, st);
      } finally {
        if (identical(_deleteChains[id], chain)) _deleteChains.remove(id);
      }
    });
    return chain;
  }

  /// 测试隔离用；调用前必须确保没有尚未结束的写链。
  @visibleForTesting
  static void resetForTesting() {
    _cache.clear();
    _upsertChains.clear();
    _deletedConversations.clear();
    _deleteChains.clear();
    _activeIntents.clear();
    _hostWriteChains.clear();
    _invalidateActiveCache();
  }

  static Map<String, dynamic> _toRow(Conversation c) => {
        'id': c.id,
        'hostId': c.hostId,
        'title': c.title,
        'titleSource': c.titleSource,
        'messages': jsonEncode(c.messages.map(_msgToJson).toList()),
        'agentLogs': c.rawAgentLogsJson ??
            jsonEncode(c.agentLogs.map(_logToJson).toList()),
        'summary': c.summary,
        'rollingSummary': c.rollingSummary,
        'summarizedUpToIndex': c.summarizedUpToIndex,
        'createdAt': c.createdAt.millisecondsSinceEpoch,
        'updatedAt': c.updatedAt.millisecondsSinceEpoch,
        'isActive': c.isActive ? 1 : 0,
      };

  static Conversation _fromRow(Map<String, dynamic> r) {
    final c = Conversation()
      ..id = r['id'] as String
      ..hostId = r['hostId'] as String
      ..title = r['title'] as String
      ..titleSource = r['titleSource'] as String? ??
          // 旧数据库行没有该列：存量标题一律视为「不可被 AI 自动改写」
          Conversation.titleSourceUser
      ..messages = (jsonDecode(r['messages'] as String) as List)
          .map((e) => _msgFromJson(e as Map<String, dynamic>))
          .toList()
      ..setAgentLogsJson(r['agentLogs'] as String?)
      ..summary = r['summary'] as String?
      ..rollingSummary = r['rollingSummary'] as String?
      ..summarizedUpToIndex = r['summarizedUpToIndex'] as int? ?? 0
      ..createdAt = DateTime.fromMillisecondsSinceEpoch(r['createdAt'] as int)
      ..updatedAt = DateTime.fromMillisecondsSinceEpoch(r['updatedAt'] as int)
      ..isActive = (r['isActive'] as int?) == 1;
    return c;
  }

  static Map<String, dynamic> _msgToJson(ConvMessage m) => {
        'role': m.role,
        'content': m.content,
        'timestamp': m.timestamp.toIso8601String(),
        'command': m.command,
        'commandSuccess': m.commandSuccess,
        'events': m.events?.map(_eventToJson).toList(),
        'summary': m.summary,
        'rolledUp': m.rolledUp,
      };

  static ConvMessage _msgFromJson(Map<String, dynamic> j) {
    final m = ConvMessage()
      ..role = j['role'] as String
      ..content = j['content'] as String
      ..timestamp = DateTime.parse(j['timestamp'] as String)
      ..command = j['command'] as String?
      ..commandSuccess = j['commandSuccess'] as bool?
      ..summary = j['summary'] as String?
      ..rolledUp = j['rolledUp'] as bool? ?? false;
    final evs = j['events'];
    if (evs is List) {
      m.events =
          evs.map((e) => _eventFromJson(e as Map<String, dynamic>)).toList();
    }
    return m;
  }

  /// 事件 ↔ JSON（公开给测试）。
  ///
  /// 存在的理由不是"方便测试"，而是让"字段漏序列化"这件事可被断言：
  /// 内存里有、库里没有，重启后同一张命令卡会从"可完整回滚 + 5 台主机"
  /// 退化成一句普通命令 —— 历史与当时看到的不是同一件事。
  @visibleForTesting
  static Map<String, dynamic> eventToJson(AgentEvent e) => _eventToJson(e);

  @visibleForTesting
  static AgentEvent eventFromJson(Map<String, dynamic> j) => _eventFromJson(j);

  static Map<String, dynamic> _eventToJson(AgentEvent e) => {
        'id': e.id,
        'type': e.type.name,
        'timestamp': e.timestamp.toIso8601String(),
        'text': e.text,
        'command': e.command,
        'commandId': e.commandId,
        'description': e.description,
        'dangerous': e.dangerous,
        'blocked': e.blocked,
        'success': e.success,
        'output': e.output,
        'error': e.error,
        'options': e.options,
        'question': e.question,
        'summary': e.summary,
        'chosenAnswer': e.chosenAnswer,
        'finishState': e.finishState?.name,
        'hostId': e.hostId,
        'toolName': e.toolName,
        'riskLevel': e.riskLevel,
        'permissionDecision': e.permissionDecision,
        // 这三个必须在库里有一份：它们决定"历史记录怎么讲述当时发生的事"。
        // 只放在内存里，重启后同一张命令卡会从"可完整回滚 + 5 台主机"退化成
        // 一句普通命令 —— 历史与当时看到的不是同一件事。
        'reversibility': e.reversibility,
        'confirmContext': e.confirmContext,
        'noticeKind': e.noticeKind,
        'durationMs': e.durationMs,
        'exitCode': e.exitCode,
        'failureKind': e.failureKind,
        'outputTotalChars': e.outputTotalChars,
        'outputTruncated': e.outputTruncated,
        'outputTail': e.outputTail,
        'diffAdditions': e.diffAdditions,
        'diffDeletions': e.diffDeletions,
        'operationReport': e.operationReport?.toJson(),
        'planSteps':
            e.planSteps?.map((s) => s.toJson()).toList(growable: false),
        'hostResults':
            e.hostResults?.map((hostId, r) => MapEntry(hostId, r.toJson())),
        'isStreaming': e.isStreaming,
      };

  static AgentEvent _eventFromJson(Map<String, dynamic> j) {
    final rawReport = j['operationReport'];
    final e = AgentEvent()
      ..id = j['id'] as String
      ..type = AgentEventType.values.byName(j['type'] as String)
      ..timestamp = DateTime.parse(j['timestamp'] as String)
      ..text = j['text'] as String?
      ..command = j['command'] as String?
      ..commandId = j['commandId'] as String?
      ..description = j['description'] as String?
      ..dangerous = j['dangerous'] as bool?
      ..blocked = j['blocked'] as bool?
      ..success = j['success'] as bool?
      ..output = j['output'] as String?
      ..error = j['error'] as String?
      ..options = (j['options'] as List?)?.map((e) => e as String).toList()
      ..question = j['question'] as String?
      ..chosenAnswer = j['chosenAnswer'] as String?
      ..summary = j['summary'] as String?
      ..finishState =
          AgentFinishState.values.asNameMap()[j['finishState'] as String?]
      ..hostId = j['hostId'] as String?
      ..toolName = j['toolName'] as String?
      ..riskLevel = j['riskLevel'] as String?
      ..permissionDecision = j['permissionDecision'] as String?
      ..reversibility = j['reversibility'] as String?
      ..confirmContext = j['confirmContext'] as String?
      ..noticeKind = j['noticeKind'] as String?
      ..durationMs = (j['durationMs'] as num?)?.toInt()
      ..exitCode = (j['exitCode'] as num?)?.toInt()
      ..failureKind = j['failureKind'] as String?
      ..outputTotalChars = (j['outputTotalChars'] as num?)?.toInt()
      ..outputTruncated = j['outputTruncated'] as bool?
      ..outputTail = j['outputTail'] as String?
      ..diffAdditions = (j['diffAdditions'] as num?)?.toInt()
      ..diffDeletions = (j['diffDeletions'] as num?)?.toInt()
      ..operationReport = rawReport is Map
          ? OperationReport.fromJson(Map<String, dynamic>.from(rawReport))
          : null
      ..planSteps = _planSteps(j['planSteps'])
      ..hostResults = _hostResults(j['hostResults'])
      ..isStreaming = j['isStreaming'] as bool? ?? false;
    return e;
  }

  static Map<String, HostExecutionResult>? _hostResults(Object? raw) {
    if (raw is! Map) return null;
    final results = <String, HostExecutionResult>{};
    raw.forEach((key, value) {
      if (key is String && value is Map) {
        results[key] =
            HostExecutionResult.fromJson(Map<String, dynamic>.from(value));
      }
    });
    return results.isEmpty ? null : results;
  }

  static List<PlanStep>? _planSteps(Object? raw) {
    if (raw is! List) return null;
    final steps = raw
        .whereType<Map>()
        .map((e) => PlanStep.fromJson(Map<String, dynamic>.from(e)))
        .where((e) => e.title.trim().isNotEmpty)
        .toList(growable: false);
    return steps.isEmpty ? null : steps;
  }

  static Map<String, dynamic> _logToJson(ConvAgentLog l) => {
        'timestamp': l.timestamp.toIso8601String(),
        'level': l.level,
        'tag': l.tag,
        'message': l.message,
      };
}

// ═══════════════════════════════════════════════════════════
// ChangeRecordsDao
// ═══════════════════════════════════════════════════════════
class ChangeRecordsDao {
  /// 测试注入；生产使用全局 DbInit.db
  static Database? databaseOverride;
  static Database get _db => databaseOverride ?? DbInit.db;

  /// 台账保留期：与审计日志一致（[AuditLogsDao.retention] = 90 天）。
  ///
  /// 依据：台账行只增不减，长期使用后单表可达数万乃至十万行；超过保留期
  /// 的记录已无操作价值却持续拖慢查询与备份。裁剪前先导出（[pruneExpired]），
  /// 不会凭空丢证据。
  static Duration retention = const Duration(days: 90);

  /// 单轮裁剪上限：避免启动时一次性导出/删除大量行造成 I/O 峰值
  /// （与审计日志 [AuditLogsDao.maxTrimPerRun] 同口径）。
  static const int maxTrimPerRun = 2000;

  /// 导出目录（测试注入）；默认与数据库同级的 `change-export/`
  static Directory? exportDirOverride;

  /// 最近一次保留期导出的落盘目录（供 UI 提示）
  static String? lastExportPath;

  /// 是否有尚未告知用户的保留期导出
  static bool exportNoticePending = false;

  static Future<List<ChangeRecord>> getAll() async {
    final rows = await _db.query('change_records',
        orderBy: 'timestamp DESC, id DESC');
    return rows.map(_fromRow).toList();
  }

  /// 按 id 取单条（回滚落账等写路径使用）
  static Future<ChangeRecord?> getById(String id) async {
    final rows = await _db
        .query('change_records', where: 'id = ?', whereArgs: [id], limit: 1);
    return rows.isEmpty ? null : _fromRow(rows.first);
  }

  static Future<List<ChangeRecord>> getByHost(String hostId,
      {int? limit}) async {
    final rows = await _db.query('change_records',
        where: 'hostId = ?',
        whereArgs: [hostId],
        orderBy: 'timestamp DESC, id DESC',
        limit: limit);
    return rows.map(_fromRow).toList();
  }

  /// 可回滚（有远程回滚命令，或有本机还原对）—— 与 [ChangeRecord.isRollbackable]
  /// 同口径的 SQL 表达式（下推到 WHERE / CASE，避免整表读进内存再过滤）。
  static const String _rollbackableExpr =
      "((rollbackCommand IS NOT NULL AND TRIM(rollbackCommand) <> '') "
      "OR (localRestoreFrom IS NOT NULL AND localRestoreFrom <> '' "
      "AND localRestoreTo IS NOT NULL AND localRestoreTo <> ''))";

  /// 已成功撤销（结构化状态优先，旧行回落 rolledBack 镜像）—— 与
  /// [ChangeRecord.effectiveRollbackStatus] 的 success 判定同口径。
  ///
  /// 必须用 COALESCE 把 `NULL = 'success'`（三值逻辑的 NULL）落成 0：
  /// 否则最常见的"从未尝试回滚"行（rollbackStatus IS NULL 且 rolledBack=0）
  /// 整式为 NULL，被 `NOT expr` 排除掉（onlyRollbackable 会漏掉所有未尝试
  /// 回滚的可回滚记录，hostSummaries 的 rollbackable 也会计数为 0）。
  static const String _rollbackedSuccessExpr =
      "(COALESCE(rollbackStatus = 'success', 0) "
      "OR (rollbackStatus IS NULL AND rolledBack = 1))";

  /// 构造 [queryPage] / [hostSummaries] 共用的 WHERE。
  ///
  /// 关键字匹配：command / targets / hostId 用 LIKE，hostName 与类型文案
  /// 数据库里没有，由服务层换算成 [keywordHostIds] / [keywordTypes] 传入。
  /// SQLite LIKE 对 ASCII 大小写不敏感；通配符 `%` `_` `\` 已转义。
  static ({String sql, List<Object?> args}) _buildWhere({
    String? hostId,
    ChangeType? type,
    bool onlyRollbackable = false,
    bool onlyRollbackFailed = false,
    String keyword = '',
    Set<String> keywordHostIds = const {},
    Set<ChangeType> keywordTypes = const {},
  }) {
    final clauses = <String>[];
    final args = <Object?>[];
    if (hostId != null) {
      clauses.add('hostId = ?');
      args.add(hostId);
    }
    if (type != null) {
      clauses.add('type = ?');
      args.add(type.name);
    }
    if (onlyRollbackable) {
      clauses.add('$_rollbackableExpr AND NOT $_rollbackedSuccessExpr');
    }
    if (onlyRollbackFailed) {
      clauses.add("rollbackStatus = 'failed'");
    }
    final kw = keyword.trim();
    if (kw.isNotEmpty) {
      final escaped = kw
          .replaceAll(r'\', r'\\')
          .replaceAll('%', r'\%')
          .replaceAll('_', r'\_');
      final like = '%$escaped%';
      final ors = <String>[
        r"command LIKE ? ESCAPE '\'",
        r"targets LIKE ? ESCAPE '\'",
        r"hostId LIKE ? ESCAPE '\'",
      ];
      args.addAll([like, like, like]);
      if (keywordHostIds.isNotEmpty) {
        // SQLite 对单条语句的绑定参数个数有上限（旧版默认 999），主机匹配
        // 集合随主机数增长，统一走 [_inClause] 分块（超限会直接抛
        // "too many SQL variables" 把带关键词的查询整条打挂）。
        final groups = <String>[];
        final hs = keywordHostIds.toList(growable: false);
        for (var i = 0; i < hs.length; i += _inChunkSize) {
          final end = math.min(i + _inChunkSize, hs.length);
          final chunk = hs.sublist(i, end);
          groups.add('hostId IN (${List.filled(chunk.length, '?').join(',')})');
          args.addAll(chunk);
        }
        ors.add('(${groups.join(' OR ')})');
      }
      if (keywordTypes.isNotEmpty) {
        final ts = keywordTypes.map((t) => t.name).toList(growable: false);
        ors.add('type IN (${List.filled(ts.length, '?').join(',')})');
        args.addAll(ts);
      }
      clauses.add('(${ors.join(' OR ')})');
    }
    return (sql: clauses.join(' AND '), args: args);
  }

  /// 分页查询（SQL 过滤 + 排序 + LIMIT/OFFSET），同时返回满足条件的总数。
  ///
  /// 排序 `timestamp DESC, id DESC`（同毫秒稳定序）。[limit] <= 0 时只数数。
  static Future<ChangeRecordPage> queryPage({
    String? hostId,
    ChangeType? type,
    bool onlyRollbackable = false,
    bool onlyRollbackFailed = false,
    String keyword = '',
    Set<String> keywordHostIds = const {},
    Set<ChangeType> keywordTypes = const {},
    int limit = 100,
    int offset = 0,
  }) async {
    final where = _buildWhere(
      hostId: hostId,
      type: type,
      onlyRollbackable: onlyRollbackable,
      onlyRollbackFailed: onlyRollbackFailed,
      keyword: keyword,
      keywordHostIds: keywordHostIds,
      keywordTypes: keywordTypes,
    );
    final whereSql = where.sql.isEmpty ? null : where.sql;
    final total = Sqflite.firstIntValue(await _db.rawQuery(
          'SELECT COUNT(*) FROM change_records'
          '${whereSql == null ? '' : ' WHERE $whereSql'}',
          where.args,
        )) ??
        0;
    if (total == 0 || limit <= 0 || offset >= total) {
      return ChangeRecordPage(records: const [], total: total);
    }
    final rows = await _db.query(
      'change_records',
      where: whereSql,
      whereArgs: where.args,
      orderBy: 'timestamp DESC, id DESC',
      limit: limit,
      offset: offset < 0 ? 0 : offset,
    );
    return ChangeRecordPage(
      records: rows.map(_fromRow).toList(growable: false),
      total: total,
    );
  }

  /// 按主机聚合成总览（全主机视图）：满足同样筛选条件的每台主机统计，
  /// 按最近变更时间倒序（没有变更的主机不会出现）。
  static Future<List<HostChangeSummary>> hostSummaries({
    ChangeType? type,
    bool onlyRollbackable = false,
    bool onlyRollbackFailed = false,
    String keyword = '',
    Set<String> keywordHostIds = const {},
    Set<ChangeType> keywordTypes = const {},
  }) async {
    final where = _buildWhere(
      type: type,
      onlyRollbackable: onlyRollbackable,
      onlyRollbackFailed: onlyRollbackFailed,
      keyword: keyword,
      keywordHostIds: keywordHostIds,
      keywordTypes: keywordTypes,
    );
    final whereSql = where.sql.isEmpty ? '' : ' WHERE ${where.sql}';
    final rows = await _db.rawQuery(
      'SELECT hostId, COUNT(*) AS total, MAX(timestamp) AS lastTimestamp, '
      "SUM(CASE WHEN rollbackStatus = 'failed' THEN 1 ELSE 0 END) AS rollbackFailed, "
      'SUM(CASE WHEN $_rollbackableExpr AND NOT $_rollbackedSuccessExpr '
      'THEN 1 ELSE 0 END) AS rollbackable '
      'FROM change_records$whereSql '
      'GROUP BY hostId ORDER BY lastTimestamp DESC, hostId ASC',
      where.args,
    );
    return rows
        .map((r) => HostChangeSummary(
              hostId: r['hostId'] as String,
              total: (r['total'] as num?)?.toInt() ?? 0,
              lastTimestamp: DateTime.fromMillisecondsSinceEpoch(
                  (r['lastTimestamp'] as num?)?.toInt() ?? 0),
              rollbackFailed: (r['rollbackFailed'] as num?)?.toInt() ?? 0,
              rollbackable: (r['rollbackable'] as num?)?.toInt() ?? 0,
            ))
        .toList(growable: false);
  }

  /// 按会话 id 批量取全部记录（任务步骤用），按执行顺序（旧→新）返回。
  ///
  /// 不应用页面筛选、不分页、上限无截断 —— 任务级回滚必须拿到整次任务的
  /// 完整步骤，不能因为当前列表筛选只拿到一部分。
  static Future<Map<String, List<ChangeRecord>>> getByConversationIds(
      Iterable<String> conversationIds) async {
    final ids = conversationIds
        .where((e) => e.isNotEmpty && e.trim().isNotEmpty)
        .toSet()
        .toList();
    if (ids.isEmpty) return const {};
    final out = <String, List<ChangeRecord>>{};
    // IN (...) 分块：会话 id 随「加载更多」/任务步骤累积，超过 SQLite 绑定
    // 参数上限（旧版 999）会抛 too many SQL variables，整次任务回滚取不到步。
    // 同一会话只出现在一个分块里，分块结果拼接后组内顺序仍是
    // `timestamp ASC, id ASC`。
    for (var i = 0; i < ids.length; i += _inChunkSize) {
      final end = math.min(i + _inChunkSize, ids.length);
      final chunk = ids.sublist(i, end);
      final rows = await _db.query(
        'change_records',
        where: 'conversationId IN (${List.filled(chunk.length, '?').join(',')})',
        whereArgs: chunk,
        orderBy: 'timestamp ASC, id ASC',
      );
      for (final row in rows) {
        final rec = _fromRow(row);
        final conv = rec.conversationId;
        if (conv == null || conv.isEmpty) continue;
        out.putIfAbsent(conv, () => <ChangeRecord>[]).add(rec);
      }
    }
    return out;
  }

  /// 所有本机还原记录的来源路径（回收站反查用）
  static Future<List<String>> getLocalRestorePaths() async {
    final rows = await _db.rawQuery(
      'SELECT DISTINCT localRestoreFrom FROM change_records '
      "WHERE localRestoreFrom IS NOT NULL AND localRestoreFrom <> ''",
    );
    return rows
        .map((r) => (r['localRestoreFrom'] as String?) ?? '')
        .where((s) => s.isNotEmpty)
        .toList(growable: false);
  }

  /// 按保留期裁剪超期台账：**先导出 NDJSON，导出失败则本轮不删**。
  ///
  /// 口径与审计日志（[AuditLogsDao.trimByRetention]）一致：从旧到新，按
  /// [maxTrimPerRun] 分批循环直到没有超期行。本机可还原记录
  /// （localRestoreFrom 非空）同样参与裁剪 —— 旧实现把它们永久排除，
  /// 超期后仍显示成可还原的入口。
  ///
  /// 返回本轮删掉的总行数（0 = 没有超期行，或首批导出失败而放弃）。
  /// SQLite 单条语句的绑定参数上限：旧版（3.32 之前，Android 11 及更早 /
  /// 旧桌面捆绑库）默认 999，新版 32766。500 留足余量、语句也不至于过长。
  static const int _inChunkSize = 500;

  static Future<int> pruneExpired({DateTime? now}) async {
    final cutoff =
        (now ?? DateTime.now()).subtract(retention).millisecondsSinceEpoch;

    // 保留期内全量裁剪，必须覆盖本机可还原记录（localRestoreFrom 非空）：
    // 旧实现把这类行排除在裁剪外，导致回收区条目只在磁盘周期清理时被
    // 统一删除，台账里长期留着已失效的「可还原」入口（点击发现文件已不在）。
    // 全量删除后这类行不再作为可还原入口的预览数据源（getLocalRestorePaths
    // 也不再返回已裁行）；读路径按「查不到 = 无记录」处理。
    //
    // 曾经的 maxTrimPerRun=2000 只是「一次启动最多裁 2000」，旧行累积后
    // 永远追不上；现在把它当**批大小**，一轮 while 循环直到没有超期行。
    // 每批都先导出成功再删，单批中导出失败立即停止（已完成批次保留其
    // 导出），不会删未留底的行。
    var totalDeleted = 0;
    while (true) {
      final victims = await _db.query(
        'change_records',
        where: 'timestamp < ?',
        whereArgs: [cutoff],
        orderBy: 'timestamp ASC, id ASC',
        limit: maxTrimPerRun,
      );
      if (victims.isEmpty) break;

      try {
        final dir = exportDirOverride ??
            Directory(p.join(p.dirname(_db.path), 'change-export'));
        if (!await dir.exists()) await dir.create(recursive: true);
        // 先按月份、再按月内文件去重：写盘成功但删除失败时，下次启动会把
        // 这批行再导出一次；以既有文件里的 id 去重，保证重试幂等。
        final byMonth = <String, List<Map<String, dynamic>>>{};
        for (final row in victims) {
          final ts = DateTime.fromMillisecondsSinceEpoch(
              (row['timestamp'] as num?)?.toInt() ?? 0);
          final month = '${ts.year.toString().padLeft(4, '0')}-'
              '${ts.month.toString().padLeft(2, '0')}';
          byMonth
              .putIfAbsent('change-$month.ndjson', () => [])
              .add(_redactedExportRow(row));
        }
        var wroteAny = false;
        for (final e in byMonth.entries) {
          final file = File(p.join(dir.path, e.key));
          final exported = await _existingExportIds(file);
          final pending = e.value
              .where((r) => !exported.contains(r['id'] as String? ?? ''))
              .toList(growable: false);
          if (pending.isEmpty) continue;
          final buf = StringBuffer();
          for (final row in pending) {
            buf.writeln(jsonEncode(row));
          }
          // 旧文件末行可能没有换行：直接追加会把新行粘到旧行尾部。
          final prefix = await _needsLeadingNewline(file) ? '\n' : '';
          await file.writeAsString('$prefix$buf',
              mode: FileMode.append, flush: true);
          wroteAny = true;
        }
        if (wroteAny) {
          lastExportPath = dir.path;
          exportNoticePending = true;
        }
      } catch (e) {
        agentLogger.warn('ChangeRecord',
            '保留期导出失败，本轮不裁剪台账(oldRows=${victims.length}): $e');
        return totalDeleted;
      }

      final ids = victims.map((r) => r['id'] as String).toList(growable: false);
      var deleted = 0;
      for (var i = 0; i < ids.length; i += _inChunkSize) {
        final end = math.min(i + _inChunkSize, ids.length);
        final chunk = ids.sublist(i, end);
        deleted += await _db.delete(
          'change_records',
          where: 'id IN (${List.filled(chunk.length, '?').join(',')})',
          whereArgs: chunk,
        );
      }
      totalDeleted += deleted;
      // 安全阀：本批没有真的删掉行（并发修改/异常）时退出，避免空转。
      if (deleted == 0) break;
    }
    return totalDeleted;
  }

  /// 导出行脱敏：导出目录里的 NDJSON 是明文文件，而库内是 SQLCipher 加密
  /// 的。命令/回滚命令可能带 `mysql -p***`、`Authorization:`、URL 内嵌
  /// 凭据，输出片段的敏感命令也按 [SecretRedactor.redactOutput] 整段省略，
  /// 口径与审计日志一致。
  static Map<String, dynamic> _redactedExportRow(Map<String, dynamic> row) {
    final out = Map<String, dynamic>.from(row);
    final cmd = out['command'];
    if (cmd is String && cmd.isNotEmpty) {
      out['command'] = SecretRedactor.redact(cmd);
    }
    final rb = out['rollbackCommand'];
    if (rb is String && rb.isNotEmpty) {
      out['rollbackCommand'] = SecretRedactor.redact(rb);
    }
    final rbDesc = out['rollbackDescription'];
    if (rbDesc is String && rbDesc.isNotEmpty) {
      out['rollbackDescription'] = SecretRedactor.redact(rbDesc);
    }
    final excerpt = out['outputExcerpt'];
    if (excerpt is String && excerpt.isNotEmpty) {
      out['outputExcerpt'] =
          SecretRedactor.redactOutput(cmd is String ? cmd : '', excerpt);
    }
    // targets 存的是 JSON 数组（可能含 user:pass@host、带 token 的 URL 等），
    // 与 command 同样必须脱敏后再写明文导出文件；解析不了则整串脱敏兜底。
    final targets = out['targets'];
    if (targets is String && targets.isNotEmpty) {
      try {
        final decoded = jsonDecode(targets);
        if (decoded is List) {
          out['targets'] = jsonEncode([
            for (final t in decoded)
              t is String ? SecretRedactor.redact(t) : t,
          ]);
        } else {
          out['targets'] = SecretRedactor.redact(targets);
        }
      } catch (_) {
        out['targets'] = SecretRedactor.redact(targets);
      }
    }
    return out;
  }

  /// 已有文件非空且末字节不是 `\n` 时需要先补换行再追加。
  static Future<bool> _needsLeadingNewline(File file) async {
    try {
      if (!await file.exists()) return false;
      final len = await file.length();
      if (len <= 0) return false;
      final raf = await file.open(mode: FileMode.read);
      try {
        await raf.setPosition(len - 1);
        final last = await raf.read(1);
        return last.isEmpty || last[0] != 0x0A;
      } finally {
        await raf.close();
      }
    } catch (_) {
      // 探测失败按需要补换行处理：多一个空行无害，粘连坏行有害
      return true;
    }
  }

  /// 既有导出文件中已落盘的记录 id（只用于幂等去重；破损行忽略）。
  static Future<Set<String>> _existingExportIds(File file) async {
    final ids = <String>{};
    if (!await file.exists()) return ids;
    try {
      final lines = file
          .openRead()
          .transform(utf8.decoder)
          .transform(const LineSplitter());
      await for (final line in lines) {
        if (line.isEmpty) continue;
        try {
          final obj = jsonDecode(line);
          final id = obj is Map ? obj['id'] : null;
          if (id is String && id.isNotEmpty) ids.add(id);
        } catch (_) {
          // 单行损坏（例如旧版本缺换行导致的 `}{` 粘连）不影响其他行去重；
          // 尽量把粘连行里的 id 也捞出来，避免再追加一次重复行。
          for (final m in RegExp(r'"id"\s*:\s*"([^"]+)"').allMatches(line)) {
            final id = m.group(1);
            if (id != null && id.isNotEmpty) ids.add(id);
          }
        }
      }
    } catch (e) {
      // 读不了旧文件时按空集处理：宁可重复也不漏导出
      agentLogger.warn('ChangeRecord', '读取既有导出文件失败(按空集去重): $e');
    }
    return ids;
  }

  static Future<void> upsert(ChangeRecord r) async {
    await _db.insert('change_records', _toRow(r),
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  static Future<void> delete(String id) async {
    await _db.delete('change_records', where: 'id = ?', whereArgs: [id]);
  }

  static Map<String, dynamic> _toRow(ChangeRecord r) => {
        'id': r.id,
        'hostId': r.hostId,
        'command': r.command,
        'type': r.type.name,
        'rollbackCommand': r.rollbackCommand,
        'rollbackDescription': r.rollbackDescription,
        'localRestoreFrom': r.localRestoreFrom,
        'localRestoreTo': r.localRestoreTo,
        'timestamp': r.timestamp.millisecondsSinceEpoch,
        'success': r.success ? 1 : 0,
        'username': r.username,
        'conversationId': r.conversationId,
        'rolledBack': r.rolledBack ? 1 : 0,
        'taskId': r.taskId,
        'checkpointId': r.checkpointId,
        'planId': r.planId,
        'source': r.source,
        'targets': r.targets == null ? null : jsonEncode(r.targets),
        'exitCode': r.exitCode,
        'durationMs': r.durationMs,
        'outputExcerpt': r.outputExcerpt,
        'diffAdditions': r.diffAdditions,
        'diffDeletions': r.diffDeletions,
        'rollbackStatus': r.rollbackStatus?.name,
        'rollbackAt': r.rollbackAt?.millisecondsSinceEpoch,
        'rollbackError': r.rollbackError,
      };

  /// 容错解析老库 / 半迁移数据：JSON 坏了或枚举值不认得时返回 null，
  /// 让读取层按"无该项信息"降级，而不是整行读取抛异常把台账页打崩。
  static List<String>? _parseTargets(dynamic raw) {
    if (raw is! String || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return null;
      final out = <String>[];
      for (final item in decoded) {
        if (item is String && item.isNotEmpty) out.add(item);
      }
      return out.isEmpty ? null : out;
    } catch (_) {
      return null;
    }
  }

  static ChangeRollbackStatus? _parseRollbackStatus(dynamic raw) {
    if (raw is! String || raw.isEmpty) return null;
    // 未知枚举值（降级安装 / 手工改库）回落 null，不抛 StateError
    return ChangeRollbackStatus.values.asNameMap()[raw];
  }

  static ChangeRecord _fromRow(Map<String, dynamic> r) {
    final rollbackStatus = _parseRollbackStatus(r['rollbackStatus']);
    final legacyRolledBack = (r['rolledBack'] as int?) == 1;
    final rollbackAt = r['rollbackAt'] as int?;
    return ChangeRecord(
      id: r['id'] as String,
      hostId: r['hostId'] as String,
      command: r['command'] as String,
      type: ChangeType.values.byName(r['type'] as String),
      rollbackCommand: r['rollbackCommand'] as String?,
      rollbackDescription: r['rollbackDescription'] as String?,
      localRestoreFrom: r['localRestoreFrom'] as String?,
      localRestoreTo: r['localRestoreTo'] as String?,
      source: r['source'] as String?,
      targets: _parseTargets(r['targets']),
      exitCode: (r['exitCode'] as num?)?.toInt(),
      durationMs: (r['durationMs'] as num?)?.toInt(),
      outputExcerpt: r['outputExcerpt'] as String?,
      diffAdditions: (r['diffAdditions'] as num?)?.toInt(),
      diffDeletions: (r['diffDeletions'] as num?)?.toInt(),
      rollbackStatus: rollbackStatus,
      rollbackAt: rollbackAt == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(rollbackAt),
      rollbackError: r['rollbackError'] as String?,
      timestamp: DateTime.fromMillisecondsSinceEpoch(r['timestamp'] as int),
      success: (r['success'] as int) == 1,
      username: r['username'] as String?,
      conversationId: r['conversationId'] as String?,
      rolledBack:
          rollbackStatus == ChangeRollbackStatus.success || legacyRolledBack,
      taskId: r['taskId'] as String?,
      checkpointId: r['checkpointId'] as String?,
      planId: r['planId'] as String?,
    );
  }
}

// ═══════════════════════════════════════════════════════════
// RunbooksDao
// ═══════════════════════════════════════════════════════════
class RunbooksDao {
  // 内存缓存：启动时加载，sync 读路径使用
  static List<Runbook> _cache = [];

  /// 测试注入口：与其余 DAO 同口径，未设置时用生产库。
  /// 工具层单测需要真实建表（runbook_schedule 会为已存在的工作流建计划），
  /// 而 DbInit 在测试里不可用。
  static Database? databaseOverride;
  static Database get _db => databaseOverride ?? DbInit.db;

  static Future<void> loadCache() async {
    _cache = await getAll();
  }

  /// 同步获取缓存中所有工作流
  static List<Runbook> get cached => _cache;

  /// 同步按 id 查找（从缓存）
  static Runbook? getCachedById(String id) {
    for (final r in _cache) {
      if (r.id == id) return r;
    }
    return null;
  }

  static Future<List<Runbook>> getAll() async {
    final rows = await _db.query('runbooks', orderBy: 'createdAt ASC');
    return rows.map(_fromRow).toList();
  }

  static Future<Runbook?> getById(String id) async {
    final rows = await _db
        .query('runbooks', where: 'id = ?', whereArgs: [id], limit: 1);
    return rows.isEmpty ? null : _fromRow(rows.first);
  }

  static Future<void> upsert(Runbook r) async {
    final idx = _cache.indexWhere((e) => e.id == r.id);
    if (idx >= 0) {
      _cache[idx] = r;
    } else {
      _cache.add(r);
    }
    await _db.insert('runbooks', _toRow(r),
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  static Future<void> delete(String id) async {
    _cache.removeWhere((e) => e.id == id);
    await _db.delete('runbooks', where: 'id = ?', whereArgs: [id]);
  }

  /// 执行次数 +1，并更新 lastRunAt（同步更新缓存 + 异步写库）
  static Future<void> incrementRunCount(String id) async {
    final rb = getCachedById(id);
    if (rb != null) {
      rb.runCount += 1;
      rb.lastRunAt = DateTime.now();
    }
    await _db.rawUpdate(
      "UPDATE runbooks SET runCount = runCount + 1, lastRunAt = ? WHERE id = ?",
      [DateTime.now().millisecondsSinceEpoch, id],
    );
  }

  static Map<String, dynamic> _toRow(Runbook r) => {
        'id': r.id,
        'name': r.name,
        'icon': r.icon,
        'description': r.description,
        'type': r.type.name,
        'category': r.category.name,
        'content': r.content,
        'isBuiltin': r.isBuiltin ? 1 : 0,
        'createdAt': r.createdAt.millisecondsSinceEpoch,
        'updatedAt': r.updatedAt.millisecondsSinceEpoch,
        'runCount': r.runCount,
        'lastRunAt': r.lastRunAt?.millisecondsSinceEpoch,
      };

  static Runbook _fromRow(Map<String, dynamic> r) {
    final rb = Runbook()
      ..id = r['id'] as String
      ..name = r['name'] as String
      ..icon = r['icon'] as String
      ..description = r['description'] as String?
      ..type = RunbookType.values.byName(r['type'] as String)
      ..category = RunbookCategory.values.byName(r['category'] as String)
      ..content = r['content'] as String
      ..isBuiltin = (r['isBuiltin'] as int?) == 1
      ..createdAt = DateTime.fromMillisecondsSinceEpoch(r['createdAt'] as int)
      ..updatedAt = DateTime.fromMillisecondsSinceEpoch(r['updatedAt'] as int)
      ..runCount = r['runCount'] as int? ?? 0
      ..lastRunAt = r['lastRunAt'] != null
          ? DateTime.fromMillisecondsSinceEpoch(r['lastRunAt'] as int)
          : null;
    return rb;
  }
}

// ═══════════════════════════════════════════════════════════
// RunbookSchedulesDao / RunbookRunsDao（WP7 定时 Runbook）
// ═══════════════════════════════════════════════════════════
class RunbookSchedulesDao {
  static Database? databaseOverride;
  static Database get _db => databaseOverride ?? DbInit.db;

  static List<RunbookSchedule> _cache = [];

  static Future<void> loadCache() async {
    _cache = (await getAll()).toList(growable: true);
  }

  static List<RunbookSchedule> get cached => List.unmodifiable(_cache);

  static RunbookSchedule? getCachedById(String id) {
    for (final s in _cache) {
      if (s.id == id) return s;
    }
    return null;
  }

  static Future<List<RunbookSchedule>> getAll({bool enabledOnly = false}) async {
    final rows = await _db.query(
      'runbook_schedules',
      where: enabledOnly ? 'enabled = 1' : null,
      orderBy: 'createdAt ASC',
    );
    return rows.map(_fromRow).toList(growable: false);
  }

  static Future<RunbookSchedule?> getById(String id) async {
    final rows = await _db.query('runbook_schedules',
        where: 'id = ?', whereArgs: [id], limit: 1);
    return rows.isEmpty ? null : _fromRow(rows.first);
  }

  static Future<List<RunbookSchedule>> getByRunbook(String runbookId) async {
    final rows = await _db.query('runbook_schedules',
        where: 'runbookId = ?', whereArgs: [runbookId]);
    return rows.map(_fromRow).toList(growable: false);
  }

  static Future<void> upsert(RunbookSchedule s) async {
    final idx = _cache.indexWhere((e) => e.id == s.id);
    if (idx >= 0) {
      _cache[idx] = s;
    } else {
      _cache.add(s);
    }
    await _db.insert('runbook_schedules', _toRow(s),
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  static Future<void> delete(String id) async {
    _cache.removeWhere((e) => e.id == id);
    await _db.delete('runbook_schedules', where: 'id = ?', whereArgs: [id]);
    await _db.delete('runbook_runs', where: 'scheduleId = ?', whereArgs: [id]);
  }

  static Future<void> deleteByRunbook(String runbookId) async {
    final rows = await _db.query('runbook_schedules',
        where: 'runbookId = ?', whereArgs: [runbookId]);
    for (final row in rows) {
      await delete(row['id'] as String);
    }
  }

  static Future<void> setEnabled(String id, bool enabled) async {
    final cached = getCachedById(id);
    if (cached != null) cached.enabled = enabled;
    await _db.update('runbook_schedules', {'enabled': enabled ? 1 : 0},
        where: 'id = ?', whereArgs: [id]);
  }

  static Future<void> updateRunState(
    String id, {
    DateTime? lastRunAt,
    DateTime? nextRunAt,
  }) async {
    final cached = getCachedById(id);
    if (cached != null) {
      if (lastRunAt != null) cached.lastRunAt = lastRunAt;
      if (nextRunAt != null) cached.nextRunAt = nextRunAt;
    }
    await _db.update(
      'runbook_schedules',
      {
        if (lastRunAt != null) 'lastRunAt': lastRunAt.millisecondsSinceEpoch,
        if (nextRunAt != null) 'nextRunAt': nextRunAt.millisecondsSinceEpoch,
      },
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  static Map<String, dynamic> _toRow(RunbookSchedule s) => {
        'id': s.id,
        'runbookId': s.runbookId,
        'hostIds': encodeStringList(s.hostIds),
        'cron': s.cron,
        'intervalSeconds': s.intervalSeconds,
        'permissionMode': s.permissionMode.name,
        'enabled': s.enabled ? 1 : 0,
        'notify': s.notify ? 1 : 0,
        'catchUp': s.catchUp ? 1 : 0,
        'variables': encodeVariables(s.variables),
        'lastRunAt': s.lastRunAt?.millisecondsSinceEpoch,
        'nextRunAt': s.nextRunAt?.millisecondsSinceEpoch,
        'createdAt': s.createdAt.millisecondsSinceEpoch,
      };

  static RunbookSchedule _fromRow(Map<String, dynamic> r) {
    return RunbookSchedule(
      id: r['id'] as String,
      runbookId: r['runbookId'] as String? ?? '',
      hostIds: decodeStringList(r['hostIds'] as String?),
      cron: r['cron'] as String?,
      intervalSeconds: (r['intervalSeconds'] as num?)?.toInt(),
      permissionMode: AgentPermissionMode.values
              .asNameMap()[r['permissionMode']] ??
          AgentPermissionMode.ask,
      enabled: (r['enabled'] as int?) != 0,
      notify: (r['notify'] as int?) != 0,
      catchUp: (r['catchUp'] as int?) != 0,
      variables: decodeVariables(r['variables'] as String?),
      lastRunAt: r['lastRunAt'] == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(
              (r['lastRunAt'] as num).toInt()),
      nextRunAt: r['nextRunAt'] == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(
              (r['nextRunAt'] as num).toInt()),
      createdAt: DateTime.fromMillisecondsSinceEpoch(
          (r['createdAt'] as num?)?.toInt() ?? 0),
    );
  }
}

class RunbookRunsDao {
  static Database? databaseOverride;
  static Database get _db => databaseOverride ?? DbInit.db;

  static Future<void> insert(RunbookRunRecord r) async {
    await _db.insert('runbook_runs', {
      'id': r.id,
      'scheduleId': r.scheduleId,
      'runbookId': r.runbookId,
      'startedAt': r.startedAt.millisecondsSinceEpoch,
      'finishedAt': r.finishedAt?.millisecondsSinceEpoch,
      'success': r.success ? 1 : 0,
      'status': r.status.name,
      'resultSummary': r.resultSummary,
      'error': r.error,
      'notified': r.notified ? 1 : 0,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  static Future<void> finish(
    String id, {
    required RunbookRunStatus status,
    required bool success,
    String? summary,
    String? error,
    DateTime? finishedAt,
    bool? notified,
  }) async {
    await _db.update(
      'runbook_runs',
      {
        'finishedAt':
            (finishedAt ?? DateTime.now()).millisecondsSinceEpoch,
        'success': success ? 1 : 0,
        'status': status.name,
        'resultSummary': summary,
        'error': error,
        if (notified != null) 'notified': notified ? 1 : 0,
      },
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  /// 通知发送完成后回写“是否通知”。
  static Future<void> markNotified(String id, {required bool notified}) {
    return _db.update(
      'runbook_runs',
      {'notified': notified ? 1 : 0},
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  static Future<List<RunbookRunRecord>> getBySchedule(
    String scheduleId, {
    int limit = 20,
  }) async {
    final rows = await _db.query(
      'runbook_runs',
      where: 'scheduleId = ?',
      whereArgs: [scheduleId],
      orderBy: 'startedAt DESC',
      limit: limit,
    );
    return rows.map(_fromRow).toList(growable: false);
  }

  static Future<List<RunbookRunRecord>> getRecent({int limit = 100}) async {
    final rows = await _db.query('runbook_runs',
        orderBy: 'startedAt DESC', limit: limit);
    return rows.map(_fromRow).toList(growable: false);
  }

  static Future<void> prune({int keep = 500}) async {
    await _db.rawDelete(
      'DELETE FROM runbook_runs WHERE id NOT IN '
      '(SELECT id FROM runbook_runs ORDER BY startedAt DESC LIMIT $keep)',
    );
  }

  /// App 异常退出后遗留的 running 记录：启动时统一标记失败，避免永远“执行中”
  static Future<int> failStaleRunning({required String reason}) {
    return _db.rawUpdate(
      "UPDATE runbook_runs SET status = 'failed', success = 0, "
      'finishedAt = ?, error = COALESCE(error, ?) WHERE status = ?',
      [
        DateTime.now().millisecondsSinceEpoch,
        reason,
        RunbookRunStatus.running.name,
      ],
    );
  }

  static RunbookRunRecord _fromRow(Map<String, dynamic> r) {
    return RunbookRunRecord(
      id: r['id'] as String,
      scheduleId: r['scheduleId'] as String? ?? '',
      runbookId: r['runbookId'] as String? ?? '',
      startedAt: DateTime.fromMillisecondsSinceEpoch(
          (r['startedAt'] as num?)?.toInt() ?? 0),
      finishedAt: r['finishedAt'] == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(
              (r['finishedAt'] as num).toInt()),
      success: (r['success'] as int?) == 1,
      status: RunbookRunStatus.values.asNameMap()[r['status']] ??
          RunbookRunStatus.failed,
      resultSummary: r['resultSummary'] as String?,
      error: r['error'] as String?,
      notified: (r['notified'] as int?) == 1,
    );
  }
}

// ═══════════════════════════════════════════════════════════
// SettingsDao (KV)
// ═══════════════════════════════════════════════════════════
class SettingsDao {
  // 内存缓存：启动时加载，sync 读路径使用（prompts/app_lock/command_heuristics 等）
  static final Map<String, dynamic> _cache = {};

  /// 测试可注入数据库；生产路径始终使用 DbInit.db。
  @visibleForTesting
  static Database? databaseOverride;

  static Database get _db => databaseOverride ?? DbInit.db;

  static Future<void> loadCache() async {
    _cache.clear();
    _cache.addAll(await loadAll());
  }

  /// 同步获取缓存中的设置项
  static dynamic getCached(String key, {dynamic defaultValue}) {
    return _cache[key] ?? defaultValue;
  }

  /// 同步获取整个缓存 Map（SettingsNotifier.loadSettings 使用）
  static Map<String, dynamic> get cachedMap =>
      Map<String, dynamic>.from(_cache);

  /// 异步加载所有设置
  static Future<Map<String, dynamic>> loadAll() async {
    final rows = await _db.query('settings');
    final result = <String, dynamic>{};
    for (final r in rows) {
      final key = r['key'] as String;
      final val = r['value'] as String?;
      if (val == null) continue;
      try {
        result[key] = jsonDecode(val);
      } catch (_) {
        result[key] = val;
      }
    }
    return result;
  }

  static Future<void> set(String key, dynamic value) async {
    _cache[key] = value;
    // R8: 持久化失败必须暴露（不能 silent catch）
    // 测试环境（widget_test）下 DbInit 未初始化，降级为只写缓存并 debugPrint
    // 生产环境 DbInit 必然已初始化（main.dart 顺序），不会走此分支
    // 不用 agentLogger.warn：会触发 AgentLogger._scheduleFlush() 创建 500ms Timer，
    // 在测试环境下不被清理导致 "Timer is still pending" 错误。
    // debugPrint 在 debug 模式下输出控制台（开发可见），release 模式 no-op
    // 但 release 模式下生产环境不会触发此分支，无数据丢失风险。
    if (databaseOverride == null && !DbInit.isInitialized) {
      debugPrint('[SettingsDao] WARN: DbInit 未初始化，set($key) 仅写缓存，未持久化');
      return;
    }
    final encoded = jsonEncode(value);
    await _db.insert('settings', {'key': key, 'value': encoded},
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  static Future<void> remove(String key) async {
    _cache.remove(key);
    // R8: 与 set() 一致的防御：DbInit 未初始化时仅清缓存
    if (databaseOverride == null && !DbInit.isInitialized) {
      debugPrint('[SettingsDao] WARN: DbInit 未初始化，remove($key) 仅清缓存，未持久化');
      return;
    }
    await _db.delete('settings', where: 'key = ?', whereArgs: [key]);
  }

  static Future<void> clear() async {
    _cache.clear();
    await _db.delete('settings');
  }
}

// ═══════════════════════════════════════════════════════════
// AuditLogsDao
// ═══════════════════════════════════════════════════════════
class AuditLogsDao {
  static const _maxEntries = 1000;
  static Database? databaseOverride;
  static Database get _db => databaseOverride ?? DbInit.db;

  // 内存缓存：最近 N 条审计日志，启动时加载
  // AuditLogger 的 sync 读方法（getLogsForHost/getRecentLogs）依赖此缓存
  static final List<Map<String, dynamic>> _cache = [];

  static Future<void> loadCache() async {
    _cache.clear();
    final rows = await _db.query('audit_logs',
        orderBy: 'timestamp DESC', limit: _maxEntries);
    for (final r in rows.reversed) {
      _cache.add(_rowToMap(r));
    }
    // 旧版本可能留下超过上限的行；启动时收敛一次 —— 但不再"删到 1000 条为止"，
    // 而是走保留期裁剪（先导出再删，见 trimByRetention）。
    await trimByRetention();
  }

  /// 注入内存库重放 [loadCache] 的用例结束后还原全局缓存：`_cache` 是静态的，
  /// 不清掉的话同进程后面的测试会在审计区看到上个用例的假行。
  @visibleForTesting
  static void resetCacheForTesting() => _cache.clear();

  /// 清洗存量审计日志中的明文凭据（安全审查 P3）
  ///
  /// 新写入已在 [AuditLogger.log] 收口脱敏，但历史行仍是明文。
  ///
  /// 脱敏本身幂等，但**扫描不是免费的**：每次启动全表读一遍再逐行跑正则，
  /// 会把启动路径白白拖长，而且和 [loadCache] 重复读同一批行。因此加一次性
  /// 标记，成功跑完就不再扫。标记带版本号 —— 将来脱敏规则扩充时改 key 即可
  /// 重新触发清洗。
  ///
  /// 只扫会存活下来的行：超出 [_maxEntries] 的旧行随后会被 [loadCache] 整体
  /// 删掉，清洗它们纯属浪费。首次升级时这一步的成本因此也被封顶在 1000 行。
  ///
  /// **必须在本 DAO 的 [loadCache] 之前调用** —— 否则内存缓存里仍是旧明文，
  /// 审计 UI 与 `/export` 会继续把凭据吐出去。
  static const String _purgeMarkerKey = 'audit_secrets_purged_v1';

  static Future<void> purgeLegacySecrets() async {
    if (!DbInit.isInitialized) return;
    try {
      // 不能用 migration_meta 标记当跳过闸门：旧版本只扫最近 1000 行就写了
      // 标记，标记在并不代表旧行都干净（旧实现连超期未裁的旧行都没扫）。
      // 每次启动按主键游标扫完整张表；脱敏幂等，已干净的行不会产生 UPDATE。
      // 批大小沿用 [_maxEntries]（1000）：旧实现一次查询的上限。
      int? lastId;
      var changed = 0;
      while (true) {
        final rows = await DbInit.db.query(
          'audit_logs',
          columns: ['id', 'command', 'output'],
          where: lastId == null ? null : 'id > ?',
          whereArgs: lastId == null ? null : [lastId],
          orderBy: 'id ASC',
          limit: _maxEntries,
        );
        if (rows.isEmpty) break;
        lastId = rows.last['id'] as int;

        final batch = DbInit.db.batch();
        var batchChanged = 0;
        for (final row in rows) {
          final command = row['command'] as String? ?? '';
          final output = row['output'] as String?;
          final safeCommand = SecretRedactor.redact(command);
          // 输出侧判定要用原始命令：键名被替换后就判不出敏感命令
          final safeOutput = output == null
              ? null
              : SecretRedactor.redactOutput(command, output);
          if (safeCommand == command && safeOutput == output) continue;

          batch.update(
            'audit_logs',
            {'command': safeCommand, 'output': safeOutput},
            where: 'id = ?',
            whereArgs: [row['id']],
          );
          batchChanged++;
        }
        if (batchChanged > 0) {
          await batch.commit(noResult: true);
          changed += batchChanged;
        }
        if (rows.length < _maxEntries) break;
      }

      if (changed > 0) {
        debugPrint('[AuditLogsDao] 存量审计日志已脱敏: $changed 条');
      }
      // 标记只作记录保留，不再是“已扫完”的依据。
      await _markPurged();
    } catch (e) {
      // 清洗失败不应阻断启动；新写入路径已安全。
      // 不写标记 —— 下次启动重试。
      debugPrint('[AuditLogsDao] 存量脱敏失败: $e');
    }
  }

  static Future<void> _markPurged() async {
    try {
      await DbInit.db.insert('migration_meta', {
        'key': _purgeMarkerKey,
        'value': DateTime.now().millisecondsSinceEpoch.toString(),
      });
    } catch (_) {
      // 标记写失败只是下次多扫一遍，不影响正确性
    }
  }

  /// 同步获取缓存中指定 host 的审计日志（正序：最早到最新）
  static List<Map<String, dynamic>> getCachedLogsForHost(String hostId,
      {int limit = 100}) {
    final result = <Map<String, dynamic>>[];
    for (int i = _cache.length - 1; i >= 0 && result.length < limit; i--) {
      if (_cache[i]['hostId'] == hostId) {
        result.add(_cache[i]);
      }
    }
    return result.reversed.toList(growable: false);
  }

  /// 同步获取最近的审计日志（倒序：最新在前）
  static List<Map<String, dynamic>> getCachedRecentLogs({int limit = 100}) {
    final result = <Map<String, dynamic>>[];
    for (int i = _cache.length - 1; i >= 0 && result.length < limit; i--) {
      result.add(_cache[i]);
    }
    return result;
  }

  static Future<void> add({
    required String hostId,
    required String command,
    required String safetyLevel,
    String? output,
    required bool executed,
    Map<String, dynamic>? metadata,
  }) async {
    final entry = {
      'timestamp': DateTime.now().toIso8601String(),
      'hostId': hostId,
      'command': command,
      'safetyLevel': safetyLevel,
      'output': output,
      'executed': executed,
      if (metadata != null) 'metadata': metadata,
    };
    // 同步更新缓存
    _cache.add(entry);
    final overflow = _cache.length - _maxEntries;
    if (overflow > 0) {
      _cache.removeRange(0, overflow);
    }
    // 异步写入数据库
    // 与 SettingsDao / KnowledgeRulesDao 同口径：DbInit 未初始化时只写缓存
    // （单测路径），生产环境 main.dart 已保证 DbInit 先于本 DAO 使用完成初始化。
    if (databaseOverride == null && !DbInit.isInitialized) {
      debugPrint('[AuditLogsDao] WARN: DbInit 未初始化，add() 仅写缓存');
      return;
    }
    await _db.insert('audit_logs', {
      'timestamp': DateTime.now().millisecondsSinceEpoch,
      'hostId': hostId,
      'command': command,
      'safetyLevel': safetyLevel,
      'output': output,
      'executed': executed ? 1 : 0,
      if (metadata != null) 'metadata': jsonEncode(metadata),
    });
    // 容量控制（§9）：不再"超 1000 行就静默 DELETE"。
    // 现在按保留期裁剪，且**裁剪前先导出**；导出失败则本轮不删。
    // 裁剪有代价（一次查询 + 可能一次写文件），所以不每条命令都做，
    // 攒够 _trimEvery 条再收敛一次。
    _addsSinceTrim++;
    if (_addsSinceTrim >= _trimEvery) {
      _addsSinceTrim = 0;
      await trimByRetention();
    }
  }

  // ── 保留期裁剪（§9）─────────────────────────────────────────

  /// 审计保留期。默认 90 天；按**时间**裁剪，不按行数。
  ///
  /// 为什么换掉行数：1000 行在忙碌一天里就会被写满，等于用户昨天的操作
  /// 记录今天就没了。而"可追溯"是这个功能的全部意义 —— 用行数裁剪等于
  /// 一边承诺可追溯一边把证据删掉。
  static Duration retention = const Duration(days: 90);

  /// 磁盘保护上限（**不是**主策略）
  ///
  /// 保留期是策略，这个是兜底：某个高频会话在 90 天内写出几十万行会把盘吃满。
  /// 命中时同样先导出再删，不会凭空消失。
  static const int diskGuardEntries = 50000;

  /// 单轮最多处理多少行（导出是 I/O，不能一口气把几万行全写盘）
  static const int maxTrimPerRun = 2000;

  /// 攒多少条 add 之后再收敛一次
  static const int _trimEvery = 200;
  static int _addsSinceTrim = 0;

  /// 最近一次导出落盘的目录（供 UI 提示"历史审计已导出到 …"）
  static String? lastExportPath;

  /// 是否有尚未告知用户的导出（由审计页读取后清除）
  static bool exportNoticePending = false;

  /// 测试注入导出目录（与 ChangeRecordsDao.exportDirOverride 同一模式），
  /// 生产走 null → 数据库同级的 audit-export/。
  static Directory? exportDirOverride;

  /// 导出目录：与数据库同级的 `audit-export/`
  static Future<Directory> exportDir() async {
    final override = exportDirOverride;
    final dir = override ??
        Directory(p.join(p.dirname(DbInit.db.path), 'audit-export'));
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  /// 把审计行按月份分组，生成 NDJSON（每行一条记录）。
  ///
  /// 纯函数：不碰数据库、不碰磁盘，方便直接验"导出内容是不是原始记录"。
  /// 文件名用 `audit-YYYY-MM.ndjson`：按月分文件，单文件不会无限增长，
  /// 也便于用户按月取证。
  static Map<String, String> exportBatches(List<Map<String, dynamic>> rows) {
    final byMonth = <String, StringBuffer>{};
    for (final row in rows) {
      // 导出的 NDJSON 是明文文件，库内是 SQLCipher 加密的：序列化前必须
      // 过 SecretRedactor（与审计写入/台账导出同一套规则），否则导出会把
      // 命令里的密码/token 原样写到磁盘。脱敏幂等，重复导出不会叠加。
      final safe = redactAuditExportRow(row);
      final ts = (safe['timestamp'] ?? '').toString();
      // timestamp 在缓存里是 ISO8601（_rowToMap 已转换），取前 7 位即 YYYY-MM。
      // 必须校验形状：文件名是从数据里拼出来的，随便什么字符串都能变成
      // `audit-garbage.ndjson` / `audit-../../x.ndjson` —— 数据不该决定路径。
      final month = RegExp(r'^\d{4}-\d{2}').hasMatch(ts) ? ts.substring(0, 7) : 'unknown';
      final buf = byMonth.putIfAbsent(month, StringBuffer.new);
      buf.writeln(jsonEncode(safe));
    }
    return {
      for (final e in byMonth.entries) 'audit-${e.key}.ndjson': e.value.toString(),
    };
  }

  /// 导出 / 明文落盘前的最后一道脱敏（命令、输出、metadata 递归字符串）。
  /// metadata 结构里也可能带参数细节，所以递归处理所有字符串值。
  static Map<String, dynamic> redactAuditExportRow(
      Map<String, dynamic> row) {
    final out = Map<String, dynamic>.from(row);
    final command = out['command'];
    if (command is String) {
      out['command'] = SecretRedactor.redact(command);
    }
    final output = out['output'];
    if (output is String) {
      out['output'] = SecretRedactor.redactOutput(
          command is String ? command : '', output);
    }
    final metadata = out['metadata'];
    if (metadata != null) {
      out['metadata'] = _redactJson(metadata);
    }
    return out;
  }

  static dynamic _redactJson(dynamic value) {
    if (value is String) return SecretRedactor.redact(value);
    if (value is List) return value.map(_redactJson).toList(growable: false);
    if (value is Map) {
      return {
        for (final e in value.entries)
          e.key.toString(): _redactJson(e.value),
      };
    }
    return value;
  }

  /// 追加写入导出文件，返回实际写入的文件路径。
  ///
  /// 幂等：先读既有 NDJSON 里的 id（旧格式行没有 id 时按原样追加，保持
  /// 兼容），已存在的 id 不再重复写入 —— 写盘成功但删库失败时，下次启动
  /// 重试不会把同一行再导出一遍。
  static Future<List<String>> appendExport(
      Directory dir, Map<String, String> batches) async {
    final written = <String>[];
    for (final e in batches.entries) {
      final file = File(p.join(dir.path, e.key));
      final seen = <String>{};
      if (await file.exists()) {
        final lines = await file.readAsLines();
        for (final line in lines) {
          final trimmed = line.trim();
          if (trimmed.isEmpty) continue;
          try {
            final decoded = jsonDecode(trimmed);
            if (decoded is Map && decoded['id'] != null) {
              seen.add(decoded['id'].toString());
            }
          } catch (_) {
            // 旧文件里有损坏行不应阻塞新的导出；忽略该行即可。
          }
        }
      }
      final incoming = <String>[];
      for (final line in e.value.split('\n')) {
        final trimmed = line.trim();
        if (trimmed.isEmpty) continue;
        try {
          final decoded = jsonDecode(trimmed);
          final id = decoded is Map ? decoded['id']?.toString() : null;
          if (id != null && !seen.add(id)) continue;
        } catch (_) {
          // 非法 JSON 保持原样写出，不能静默丢数据。
        }
        incoming.add(trimmed);
      }
      if (incoming.isEmpty) continue;
      final prefix = await _auditNeedsLeadingNewline(file) ? '\n' : '';
      await file.writeAsString('$prefix${incoming.join('\n')}\n',
          mode: FileMode.append, flush: true);
      written.add(file.path);
    }
    return written;
  }

  /// 既有文件非空且末字节不是换行时，追加前先补换行，避免两行粘在一起。
  static Future<bool> _auditNeedsLeadingNewline(File file) async {
    try {
      if (!await file.exists()) return false;
      final len = await file.length();
      if (len <= 0) return false;
      final raf = await file.open(mode: FileMode.read);
      try {
        await raf.setPosition(len - 1);
        final last = await raf.read(1);
        return last.isNotEmpty && last.first != 0x0A;
      } finally {
        await raf.close();
      }
    } catch (_) {
      return false;
    }
  }

  /// 按保留期裁剪。**先导出，导出失败就不删**。
  ///
  /// 返回删掉的行数（0 表示没有需要裁剪的，或导出失败而放弃）。
  static Future<int> trimByRetention() async {
    if (!DbInit.isInitialized && databaseOverride == null) return 0;

    final cutoff = DateTime.now()
        .subtract(retention)
        .millisecondsSinceEpoch;
    var victims = await _db.query(
      'audit_logs',
      where: 'timestamp < ?',
      whereArgs: [cutoff],
      orderBy: 'timestamp ASC',
      limit: maxTrimPerRun,
    );

    if (victims.isEmpty) {
      // 没超期也要看磁盘保护上限
      final total = Sqflite.firstIntValue(
              await _db.rawQuery('SELECT COUNT(*) FROM audit_logs')) ??
          0;
      final over = total - diskGuardEntries;
      if (over > 0) {
        victims = await _db.query(
          'audit_logs',
          orderBy: 'timestamp ASC',
          limit: over > maxTrimPerRun ? maxTrimPerRun : over,
        );
      }
    }
    if (victims.isEmpty) return 0;

    // 先导出：这一步失败就整轮放弃。宁可让盘慢慢变大，也不能删掉没留底的历史。
    try {
      final dir = await exportDir();
      await appendExport(dir, exportBatches(victims.map(_rowToMap).toList()));
      lastExportPath = dir.path;
      exportNoticePending = true;
    } catch (e) {
      debugPrint('[AuditLogsDao] 导出失败，本轮不裁剪: $e');
      return 0;
    }

    final ids = victims.map((r) => r['id']).toList();
    final placeholders = List.filled(ids.length, '?').join(',');
    return _db.delete(
      'audit_logs',
      where: 'id IN ($placeholders)',
      whereArgs: ids,
    );
  }

  static Future<List<Map<String, dynamic>>> getLogsForHost(String hostId, {int limit = 100}) async {
    // 走 `_db`（override 优先）而不是 `DbInit.db`：本 DAO 的 `databaseOverride`
    // 就是给测试注入内存库用的，绕开它会让所有"审计落库后读回"的用例直接
    // 撞上 DbInit 未初始化的断言。
    final rows = await _db.query('audit_logs',
        where: 'hostId = ?', whereArgs: [hostId],
        orderBy: 'timestamp DESC', limit: limit);
    return rows.map(_rowToMap).toList().reversed.toList();
  }

  static Future<List<Map<String, dynamic>>> getRecentLogs(
      {int limit = 100}) async {
    final rows =
        await _db.query('audit_logs', orderBy: 'timestamp DESC', limit: limit);
    return rows.map(_rowToMap).toList();
  }

  static Map<String, dynamic> _rowToMap(Map<String, dynamic> r) {
    final rawMetadata = r['metadata'];
    Map<String, dynamic>? metadata;
    if (rawMetadata is String && rawMetadata.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawMetadata);
        if (decoded is Map<String, dynamic>) metadata = decoded;
      } catch (e) {
        debugPrint('[AuditLogsDao] 元数据解析失败: $e');
      }
    } else if (rawMetadata is Map<String, dynamic>) {
      metadata = rawMetadata;
    }
    return {
      // 导出必须带稳定 id：appendExport 靠它跨重试去重（旧导出没有 id 的
      // 行仍按原样保留/追加，不丢历史）。
      'id': r['id'],
      'timestamp': DateTime.fromMillisecondsSinceEpoch(r['timestamp'] as int)
          .toIso8601String(),
      'hostId': r['hostId'],
      'command': r['command'],
      'safetyLevel': r['safetyLevel'],
      'output': r['output'],
      'executed': (r['executed'] as int) == 1,
      if (metadata != null) 'metadata': metadata,
    };
  }
}

// ═══════════════════════════════════════════════════════════
// CommandHistoryDao
// ═══════════════════════════════════════════════════════════
/// 终端命令历史（P2）。同一行命令合并成一条，只推进 usedAt / useCount。
///
/// 面板要「即开即有」，所以整表进内存（上限 [_maxEntries] 行，量级几百 KB）。
class CommandHistoryDao {
  static const int _maxEntries = 500;

  /// 内存缓存：按 usedAt 倒序（最近在前），启动时加载
  static final List<CommandHistoryEntry> _cache = [];

  static bool _warnedNoDb = false;

  static Future<void> loadCache() async {
    _cache.clear();
    final rows = await DbInit.db
        .query('command_history', orderBy: 'usedAt DESC', limit: _maxEntries);
    for (final r in rows) {
      _cache.add(CommandHistoryEntry(
        id: r['id'] as int,
        command: r['command'] as String,
        hostId: r['hostId'] as String?,
        usedAt: DateTime.fromMillisecondsSinceEpoch(r['usedAt'] as int),
        useCount: r['useCount'] as int,
      ));
    }
    // 旧版本可能留下超上限的行；启动时一次性收敛
    await DbInit.db.rawDelete(
      'DELETE FROM command_history WHERE id NOT IN '
      '(SELECT id FROM command_history ORDER BY usedAt DESC LIMIT ?)',
      [_maxEntries],
    );
  }

  /// 同步获取缓存（最近在前）
  static List<CommandHistoryEntry> get cached => List.unmodifiable(_cache);

  /// 记录一条命令。已存在则提到最前并累加次数。
  ///
  /// 由终端输入路径调用（每次回车），DbInit 未初始化时只写缓存 —— 与
  /// SettingsDao 同口径，避免在 widget 测试里触碰数据库。
  static Future<void> record(String command, {String? hostId}) async {
    final now = DateTime.now();
    final entryIdx = _cache.indexWhere((e) => e.command == command);
    if (entryIdx < 0) {
      _cache.insert(
          0,
          CommandHistoryEntry(
            id: -(now.microsecondsSinceEpoch),
            command: command,
            hostId: hostId,
            usedAt: now,
            useCount: 1,
          ));
      while (_cache.length > _maxEntries) {
        _cache.removeLast();
      }
    } else {
      final old = _cache.removeAt(entryIdx);
      _cache.insert(0, old.copyWith(usedAt: now, useCount: old.useCount + 1));
    }
    final entry = _cache.first;
    if (!DbInit.isInitialized) {
      // 每条都打会把控制台刷满；只在第一次提示
      if (!_warnedNoDb) {
        _warnedNoDb = true;
        debugPrint('[CommandHistoryDao] WARN: DbInit 未初始化，record 仅写缓存，未持久化');
      }
      return;
    }
    // 缓存即真相：启动时整表加载，所以「见过」就等于行已存在，直接 UPDATE；
    // 「没见过」才 INSERT（replace 兜住同命令并发回车的罕见竞态）。
    final millis = now.millisecondsSinceEpoch;
    if (entry.id > 0) {
      await DbInit.db.update(
          'command_history',
          {
            'usedAt': millis,
            'useCount': entry.useCount,
            if (hostId != null) 'hostId': hostId,
          },
          where: 'id = ?',
          whereArgs: [entry.id]);
    } else {
      final id = await DbInit.db.insert(
          'command_history',
          {
            'command': command,
            'hostId': hostId,
            'usedAt': millis,
            'useCount': 1,
          },
          conflictAlgorithm: ConflictAlgorithm.replace);
      // 未落库的临时负 id 换成真实 id，后续 delete 才对得上
      if (_cache.first == entry) _cache[0] = entry.copyWith(id: id);
    }
  }

  /// 子串搜索（忽略大小写），保持最近在前的顺序。
  static List<CommandHistoryEntry> search(String query, {int limit = 100}) {
    final q = query.trim().toLowerCase();
    if (q.isEmpty) return cached.take(limit).toList();
    final out = <CommandHistoryEntry>[];
    for (final e in _cache) {
      if (e.command.toLowerCase().contains(q)) {
        out.add(e);
        if (out.length >= limit) break;
      }
    }
    return out;
  }

  static Future<void> delete(int id) async {
    _cache.removeWhere((e) => e.id == id);
    if (!DbInit.isInitialized) return;
    await DbInit.db.delete('command_history', where: 'id = ?', whereArgs: [id]);
  }

  static Future<void> clearAll() async {
    _cache.clear();
    if (!DbInit.isInitialized) return;
    await DbInit.db.delete('command_history');
  }
}

// ═══════════════════════════════════════════════════════════
// CredentialsFallbackDao
// ═══════════════════════════════════════════════════════════
/// AES 加密密文存储（Keychain 不可用时的降级方案）
class CredentialsFallbackDao {
  static Future<void> put(String key, String encryptedValue) async {
    await DbInit.db.insert(
        'credentials_fallback', {'key': key, 'value': encryptedValue},
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  static Future<String?> get(String key) async {
    final rows = await DbInit.db.query('credentials_fallback',
        where: 'key = ?', whereArgs: [key], limit: 1);
    return rows.isEmpty ? null : rows.first['value'] as String;
  }

  static Future<void> delete(String key) async {
    await DbInit.db
        .delete('credentials_fallback', where: 'key = ?', whereArgs: [key]);
  }

  /// 获取所有 key（用于旧数据迁移）
  static Future<List<String>> getAllKeys() async {
    final rows =
        await DbInit.db.query('credentials_fallback', columns: ['key']);
    return rows.map((r) => r['key'] as String).toList();
  }
}

// ═══════════════════════════════════════════════════════════
// HostProfilesDao（主机画像 + 上一版基线）
// ═══════════════════════════════════════════════════════════
class HostProfilesDao {
  static Database? databaseOverride;
  static Database get _db => databaseOverride ?? DbInit.db;

  static final Map<String, HostProfile> _cache = {};

  static Future<void> loadCache() async {
    _cache.clear();
    final rows = await _db.query('host_profiles');
    for (final row in rows) {
      final p = _fromRow(row);
      if (p != null) _cache[p.hostId] = p;
    }
  }

  static HostProfile? getCached(String hostId) => _cache[hostId];

  static Future<List<HostProfile>> getAll() async {
    final rows =
        await _db.query('host_profiles', orderBy: 'collectedAt DESC');
    return rows
        .map(_fromRow)
        .whereType<HostProfile>()
        .toList(growable: false);
  }

  static Future<HostProfile?> get(String hostId) async {
    final rows = await _db.query('host_profiles',
        where: 'hostId = ?', whereArgs: [hostId], limit: 1);
    return rows.isEmpty ? null : _fromRow(rows.first);
  }

  static Future<HostProfile?> getPrevious(String hostId) async {
    final rows = await _db.query('host_profiles',
        where: 'hostId = ?', whereArgs: [hostId], limit: 1);
    if (rows.isEmpty) return null;
    final raw = rows.first['previousJson'];
    if (raw is! String || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return HostProfile.fromJson(Map<String, dynamic>.from(decoded));
      }
    } catch (_) {
      // 旧数据损坏时视为没有基线
    }
    return null;
  }

  /// 写入新画像；已有画像自动滚动为上一版基线
  static Future<void> upsert(HostProfile profile) async {
    final existing = await _db.query('host_profiles',
        where: 'hostId = ?', whereArgs: [profile.hostId], limit: 1);
    String? previousJson;
    int? previousCollectedAt;
    if (existing.isNotEmpty) {
      final raw = existing.first['summaryJson'];
      if (raw is String && raw.isNotEmpty) {
        previousJson = raw;
        previousCollectedAt =
            (existing.first['collectedAt'] as num?)?.toInt();
      }
    }
    _cache[profile.hostId] = profile;
    await _db.insert(
      'host_profiles',
      {
        'hostId': profile.hostId,
        'collectedAt': profile.collectedAt.millisecondsSinceEpoch,
        'os': profile.os,
        'kernel': profile.kernel,
        'initSystem': profile.initSystem,
        'packageManager': profile.packageManager,
        'shell': profile.shell,
        'hostname': profile.hostname,
        'timezone': profile.timezone,
        'summaryJson': jsonEncode(profile.toJson()),
        'baselineHash': profile.baselineHash,
        'previousJson': previousJson,
        'previousCollectedAt': previousCollectedAt,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  static Future<void> delete(String hostId) async {
    _cache.remove(hostId);
    await _db.delete('host_profiles', where: 'hostId = ?', whereArgs: [hostId]);
  }

  static HostProfile? _fromRow(Map<String, dynamic> row) {
    final raw = row['summaryJson'];
    if (raw is! String || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return HostProfile.fromJson(Map<String, dynamic>.from(decoded));
      }
    } catch (_) {
      // 损坏行跳过
    }
    return null;
  }
}

// ═══════════════════════════════════════════════════════════
// ChangePlansDao（变更计划：执行前可审的计划卡数据）
// ═══════════════════════════════════════════════════════════
class ChangePlansDao {
  static Database? databaseOverride;
  static Database get _db => databaseOverride ?? DbInit.db;

  static List<ChangePlan> _cache = [];

  static Future<void> loadCache() async {
    final rows =
        await _db.query('change_plans', orderBy: 'createdAt DESC', limit: 200);
    _cache = rows.map(_fromRow).toList();
  }

  static ChangePlan? getCachedById(String id) {
    for (final p in _cache) {
      if (p.id == id) return p;
    }
    return null;
  }

  static Future<ChangePlan?> getById(String id) async {
    final rows = await _db
        .query('change_plans', where: 'id = ?', whereArgs: [id], limit: 1);
    return rows.isEmpty ? null : _fromRow(rows.first);
  }

  static Future<List<ChangePlan>> getByTaskId(String taskId) async {
    final rows = await _db.query('change_plans',
        where: 'taskId = ?', whereArgs: [taskId], orderBy: 'createdAt ASC');
    return rows.map(_fromRow).toList(growable: false);
  }

  static Future<void> upsert(ChangePlan plan) async {
    final idx = _cache.indexWhere((e) => e.id == plan.id);
    if (idx >= 0) {
      _cache[idx] = plan;
    } else {
      _cache.insert(0, plan);
      if (_cache.length > 200) _cache.removeLast();
    }
    await _db.insert('change_plans', _toRow(plan),
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  static Future<void> updateStatus(
    String id,
    ChangePlanStatus status, {
    DateTime? approvedAt,
    DateTime? expiresAt,
  }) async {
    final idx = _cache.indexWhere((e) => e.id == id);
    if (idx >= 0) _cache[idx] = _cache[idx].copyWith(status: status);
    await _db.rawUpdate(
      'UPDATE change_plans SET status = ?, '
      'approvedAt = COALESCE(?, approvedAt), '
      'expiresAt = COALESCE(?, expiresAt) WHERE id = ?',
      [
        status.name,
        approvedAt?.millisecondsSinceEpoch,
        expiresAt?.millisecondsSinceEpoch,
        id,
      ],
    );
  }

  /// 只保留最近 500 条计划，避免库无限增长
  static Future<void> prune({int keep = 500}) async {
    await _db.rawDelete(
      'DELETE FROM change_plans WHERE id NOT IN '
      '(SELECT id FROM change_plans ORDER BY createdAt DESC LIMIT ?)',
      [keep],
    );
    await loadCache();
  }

  static Map<String, dynamic> _toRow(ChangePlan p) => {
        'id': p.id,
        'taskId': p.taskId,
        'hostId': p.hostId,
        'targetType': p.targetType.name,
        'target': p.target,
        'command': p.command,
        'toolName': p.toolName,
        'riskLevel': p.riskLevel.name,
        'planJson': jsonEncode(p.toJson()),
        'status': p.status.name,
        'createdAt': p.createdAt.millisecondsSinceEpoch,
        'approvedAt': p.status == ChangePlanStatus.approved ||
                p.status == ChangePlanStatus.executed
            ? DateTime.now().millisecondsSinceEpoch
            : null,
        'expiresAt': null,
      };

  static ChangePlan _fromRow(Map<String, dynamic> r) {
    final raw = r['planJson'];
    if (raw is String && raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          final plan = ChangePlan.fromJson(Map<String, dynamic>.from(decoded));
          // 以行内 status 为准：planJson 可能是批准前的快照
          final status = ChangePlanStatus.values.asNameMap()[r['status']];
          return status == null ? plan : plan.copyWith(status: status);
        }
      } catch (_) {
        // 损坏行降级为空计划，不让整页崩溃
      }
    }
    return ChangePlan(
      id: r['id'] as String,
      taskId: r['taskId'] as String? ?? '',
      hostId: r['hostId'] as String? ?? 'local',
      targetType: ChangePlanTargetType.values.asNameMap()[r['targetType']] ??
          ChangePlanTargetType.command,
      target: r['target'] as String? ?? '',
      command: r['command'] as String?,
      toolName: r['toolName'] as String?,
      riskLevel: ChangePlanRisk.values.asNameMap()[r['riskLevel']] ??
          ChangePlanRisk.warn,
      rollbackPlan: '',
      status: ChangePlanStatus.values.asNameMap()[r['status']] ??
          ChangePlanStatus.pending,
      createdAt:
          DateTime.fromMillisecondsSinceEpoch((r['createdAt'] as num).toInt()),
    );
  }
}

// ═══════════════════════════════════════════════════════════
// TaskCheckpointsDao（任务级 checkpoint + 回滚条目）
// ═══════════════════════════════════════════════════════════
class TaskCheckpointsDao {
  static Database? databaseOverride;
  static Database get _db => databaseOverride ?? DbInit.db;

  /// checkpoint 主表缓存：引擎与操作单需要同步取“当前任务是否有可回滚快照”
  static List<TaskCheckpoint> _cache = [];

  /// 条目数缓存：报告渲染是同步路径，不能 await 一次 COUNT
  static final Map<String, int> _entryCounts = {};

  static Future<void> loadCache() async {
    _cache = await getAll();
    _entryCounts.clear();
    final rows = await _db.rawQuery(
        'SELECT checkpointId, COUNT(*) AS c FROM checkpoint_entries GROUP BY checkpointId');
    for (final row in rows) {
      _entryCounts[row['checkpointId'] as String] =
          (row['c'] as num?)?.toInt() ?? 0;
    }
  }

  static int cachedEntryCount(String checkpointId) =>
      _entryCounts[checkpointId] ?? 0;

  static Future<List<TaskCheckpoint>> getAll() async {
    final rows =
        await _db.query('task_checkpoints', orderBy: 'createdAt DESC');
    return rows.map(_fromRow).toList();
  }

  static TaskCheckpoint? getCachedById(String id) {
    for (final c in _cache) {
      if (c.id == id) return c;
    }
    return null;
  }

  static TaskCheckpoint? getCachedByTaskId(String taskId) {
    for (final c in _cache) {
      if (c.taskId == taskId) return c;
    }
    return null;
  }

  static Future<TaskCheckpoint?> getById(String id) async {
    final rows = await _db
        .query('task_checkpoints', where: 'id = ?', whereArgs: [id], limit: 1);
    return rows.isEmpty ? null : _fromRow(rows.first);
  }

  static Future<TaskCheckpoint?> getByTaskId(String taskId,
      {String? hostId}) async {
    final rows = await _db.query(
      'task_checkpoints',
      where: hostId == null ? 'taskId = ?' : 'taskId = ? AND hostId = ?',
      whereArgs: hostId == null ? [taskId] : [taskId, hostId],
      limit: 1,
    );
    return rows.isEmpty ? null : _fromRow(rows.first);
  }

  static Future<void> upsert(TaskCheckpoint c) async {
    final idx = _cache.indexWhere((e) => e.id == c.id);
    if (idx >= 0) {
      _cache[idx] = c;
    } else {
      _cache.add(c);
    }
    await _db.insert('task_checkpoints', _toRow(c),
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  static Future<void> updateStatus(
    String id,
    CheckpointStatus status, {
    int? sizeBytes,
    DateTime? finalizedAt,
    DateTime? expiresAt,
  }) async {
    final cached = getCachedById(id);
    if (cached != null) {
      final updated = cached.copyWith(
        status: status,
        sizeBytes: sizeBytes,
        finalizedAt: finalizedAt,
        expiresAt: expiresAt,
      );
      final idx = _cache.indexWhere((e) => e.id == id);
      _cache[idx] = updated;
    }
    await _db.rawUpdate(
      'UPDATE task_checkpoints SET status = ?, '
      'sizeBytes = COALESCE(?, sizeBytes), '
      'finalizedAt = COALESCE(?, finalizedAt), '
      'expiresAt = COALESCE(?, expiresAt) WHERE id = ?',
      [
        status.name,
        sizeBytes,
        finalizedAt?.millisecondsSinceEpoch,
        expiresAt?.millisecondsSinceEpoch,
        id,
      ],
    );
  }

  static Future<int> addSize(String id, int delta) async {
    final cached = getCachedById(id);
    final next = (cached?.sizeBytes ?? 0) + delta;
    if (cached != null) {
      final idx = _cache.indexWhere((e) => e.id == id);
      _cache[idx] = cached.copyWith(sizeBytes: next);
    }
    await _db.rawUpdate(
      'UPDATE task_checkpoints SET sizeBytes = sizeBytes + ? WHERE id = ?',
      [delta, id],
    );
    return next;
  }

  static Future<void> delete(String id) async {
    _cache.removeWhere((e) => e.id == id);
    _entryCounts.remove(id);
    await _db.delete('task_checkpoints', where: 'id = ?', whereArgs: [id]);
    await _db.delete('checkpoint_entries',
        where: 'checkpointId = ?', whereArgs: [id]);
  }

  static Future<List<TaskCheckpoint>> getExpired(DateTime now,
      {int limit = 50}) async {
    final rows = await _db.query(
      'task_checkpoints',
      where: 'expiresAt IS NOT NULL AND expiresAt < ?',
      whereArgs: [now.millisecondsSinceEpoch],
      orderBy: 'expiresAt ASC',
      limit: limit,
    );
    return rows.map(_fromRow).toList();
  }

  static Future<void> deleteExpired(DateTime now, {int limit = 50}) async {
    final rows = await _db.query(
      'task_checkpoints',
      where: 'expiresAt IS NOT NULL AND expiresAt < ?',
      whereArgs: [now.millisecondsSinceEpoch],
      orderBy: 'expiresAt ASC',
      limit: limit,
    );
    for (final row in rows) {
      final id = row['id'] as String;
      _cache.removeWhere((e) => e.id == id);
      _entryCounts.remove(id);
      await _db.delete('checkpoint_entries',
          where: 'checkpointId = ?', whereArgs: [id]);
      await _db.delete('task_checkpoints', where: 'id = ?', whereArgs: [id]);
    }
  }

  /// 采集顺序的下一个序号（按 checkpoint 单调递增）
  static Future<int> nextSequence(String checkpointId) async {
    final rows = await _db.rawQuery(
      'SELECT COALESCE(MAX(sequence), 0) AS m FROM checkpoint_entries '
      'WHERE checkpointId = ?',
      [checkpointId],
    );
    final current = (rows.first['m'] as num?)?.toInt() ?? 0;
    return current + 1;
  }

  static Future<void> insertEntry(CheckpointEntry e) async {
    await _db.insert('checkpoint_entries', _entryToRow(e),
        conflictAlgorithm: ConflictAlgorithm.replace);
    _entryCounts[e.checkpointId] = cachedEntryCount(e.checkpointId) + 1;
  }

  /// 按采集顺序返回（回滚方自行倒序遍历）
  static Future<List<CheckpointEntry>> getEntries(
      String checkpointId) async {
    final rows = await _db.query(
      'checkpoint_entries',
      where: 'checkpointId = ?',
      whereArgs: [checkpointId],
      orderBy: 'sequence ASC',
    );
    return rows.map(_entryFromRow).toList();
  }

  static Future<int> countEntries(String checkpointId) async {
    final rows = await _db.rawQuery(
      'SELECT COUNT(*) AS c FROM checkpoint_entries WHERE checkpointId = ?',
      [checkpointId],
    );
    final count = (rows.first['c'] as num?)?.toInt() ?? 0;
    _entryCounts[checkpointId] = count;
    return count;
  }

  static Map<String, dynamic> _toRow(TaskCheckpoint c) => {
        'id': c.id,
        'taskId': c.taskId,
        'hostId': c.hostId,
        'status': c.status.name,
        'sizeBytes': c.sizeBytes,
        'createdAt': c.createdAt.millisecondsSinceEpoch,
        'finalizedAt': c.finalizedAt?.millisecondsSinceEpoch,
        'expiresAt': c.expiresAt?.millisecondsSinceEpoch,
      };

  static TaskCheckpoint _fromRow(Map<String, dynamic> r) {
    return TaskCheckpoint(
      id: r['id'] as String,
      taskId: r['taskId'] as String? ?? '',
      hostId: r['hostId'] as String? ?? 'local',
      status: CheckpointStatus.values.asNameMap()[r['status']] ??
          CheckpointStatus.open,
      sizeBytes: (r['sizeBytes'] as num?)?.toInt() ?? 0,
      createdAt:
          DateTime.fromMillisecondsSinceEpoch((r['createdAt'] as num).toInt()),
      finalizedAt: r['finalizedAt'] == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(
              (r['finalizedAt'] as num).toInt()),
      expiresAt: r['expiresAt'] == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(
              (r['expiresAt'] as num).toInt()),
    );
  }

  static Map<String, dynamic> _entryToRow(CheckpointEntry e) => {
        'id': e.id,
        'checkpointId': e.checkpointId,
        'kind': e.kind.name,
        'target': e.target,
        'backupPath': e.backupPath,
        'beforeJson': jsonEncode(e.before),
        'rollbackCommand': e.rollbackCommand,
        'sequence': e.sequence,
        'createdAt': e.createdAt.millisecondsSinceEpoch,
      };

  static CheckpointEntry _entryFromRow(Map<String, dynamic> r) {
    return CheckpointEntry(
      id: r['id'] as String,
      checkpointId: r['checkpointId'] as String? ?? '',
      kind: CheckpointEntryKind.values.asNameMap()[r['kind']] ??
          CheckpointEntryKind.command,
      target: r['target'] as String? ?? '',
      backupPath: r['backupPath'] as String?,
      before: _decodeMap(r['beforeJson']),
      rollbackCommand: r['rollbackCommand'] as String?,
      sequence: (r['sequence'] as num?)?.toInt() ?? 0,
      createdAt:
          DateTime.fromMillisecondsSinceEpoch((r['createdAt'] as num).toInt()),
    );
  }

  static Map<String, dynamic> _decodeMap(Object? v) {
    if (v is! String || v.trim().isEmpty) return const {};
    try {
      final decoded = jsonDecode(v);
      return decoded is Map ? Map<String, dynamic>.from(decoded) : const {};
    } catch (_) {
      return const {};
    }
  }
}

// ═══════════════════════════════════════════════════════════
// ManagedJobsDao（托管后台作业）
// ═══════════════════════════════════════════════════════════
class ManagedJobsDao {
  static Database? databaseOverride;
  static Database get _db => databaseOverride ?? DbInit.db;

  static List<ManagedJob> _cache = [];

  static Future<void> loadCache() async {
    _cache = await _db.query('managed_jobs', orderBy: 'startedAt DESC', limit: 200)
        .then((rows) => rows.map(_fromRow).toList(growable: true));
  }

  /// 同步快照（设置页/面板首帧用）
  static List<ManagedJob> get cached => List.unmodifiable(_cache);

  static ManagedJob? getCachedById(String id) {
    for (final j in _cache) {
      if (j.id == id) return j;
    }
    return null;
  }

  static Future<List<ManagedJob>> getAll({
    String? hostId,
    bool activeOnly = false,
    int limit = 100,
  }) async {
    final where = <String>[];
    final args = <Object?>[];
    if (hostId != null && hostId.isNotEmpty) {
      where.add('hostId = ?');
      args.add(hostId);
    }
    if (activeOnly) {
      where.add("status IN ('starting','running')");
    }
    final rows = await _db.query(
      'managed_jobs',
      where: where.isEmpty ? null : where.join(' AND '),
      whereArgs: args.isEmpty ? null : args,
      orderBy: 'startedAt DESC',
      limit: limit,
    );
    return rows.map(_fromRow).toList(growable: false);
  }

  static Future<ManagedJob?> getById(String id) async {
    final rows = await _db
        .query('managed_jobs', where: 'id = ?', whereArgs: [id], limit: 1);
    return rows.isEmpty ? null : _fromRow(rows.first);
  }

  static Future<void> upsert(ManagedJob job) async {
    final idx = _cache.indexWhere((e) => e.id == job.id);
    if (idx >= 0) {
      _cache[idx] = job;
    } else {
      _cache.insert(0, job);
      if (_cache.length > 200) _cache.removeLast();
    }
    await _db.insert('managed_jobs', _toRow(job),
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  static Future<void> updateStatus(
    String id,
    ManagedJobStatus status, {
    int? exitCode,
    DateTime? finishedAt,
  }) async {
    final cached = getCachedById(id);
    if (cached != null) {
      final updated = cached.copyWith(
        status: status,
        exitCode: exitCode,
        finishedAt: finishedAt ?? DateTime.now(),
      );
      final idx = _cache.indexWhere((e) => e.id == id);
      _cache[idx] = updated;
    }
    await _db.rawUpdate(
      'UPDATE managed_jobs SET status = ?, '
      'exitCode = COALESCE(?, exitCode), '
      'finishedAt = COALESCE(?, finishedAt) WHERE id = ?',
      [
        status.name,
        exitCode,
        (finishedAt ?? DateTime.now()).millisecondsSinceEpoch,
        id,
      ],
    );
  }

  /// 每主机并发上限判定：启动中 + 运行中
  static Future<int> countActive(String hostId) async {
    final rows = await _db.rawQuery(
      "SELECT COUNT(*) AS c FROM managed_jobs "
      "WHERE hostId = ? AND status IN ('starting','running')",
      [hostId],
    );
    return (rows.first['c'] as num?)?.toInt() ?? 0;
  }

  static Future<List<ManagedJob>> getActiveByTask(String taskId) async {
    final rows = await _db.query(
      'managed_jobs',
      where: "taskId = ? AND status IN ('starting','running')",
      whereArgs: [taskId],
      orderBy: 'startedAt DESC',
    );
    return rows.map(_fromRow).toList(growable: false);
  }

  /// 过期作业（默认保留 7 天）
  static Future<List<ManagedJob>> getExpired(DateTime now, {int limit = 50}) async {
    final rows = await _db.query(
      'managed_jobs',
      where: 'expiresAt IS NOT NULL AND expiresAt < ?',
      whereArgs: [now.millisecondsSinceEpoch],
      orderBy: 'expiresAt ASC',
      limit: limit,
    );
    return rows.map(_fromRow).toList(growable: false);
  }

  static Future<void> deleteExpired(DateTime now, {int limit = 50}) async {
    final rows = await _db.query(
      'managed_jobs',
      where: 'expiresAt IS NOT NULL AND expiresAt < ?',
      whereArgs: [now.millisecondsSinceEpoch],
      orderBy: 'expiresAt ASC',
      limit: limit,
    );
    for (final row in rows) {
      final id = row['id'] as String;
      _cache.removeWhere((e) => e.id == id);
      await _db.delete('managed_jobs', where: 'id = ?', whereArgs: [id]);
    }
  }

  static Map<String, dynamic> _toRow(ManagedJob j) => {
        'id': j.id,
        'hostId': j.hostId,
        'taskId': j.taskId,
        'command': j.command,
        'description': j.description,
        'pid': j.pid,
        'logPath': j.logPath,
        'exitPath': j.exitPath,
        'status': j.status.name,
        'exitCode': j.exitCode,
        'startedAt': j.startedAt.millisecondsSinceEpoch,
        'finishedAt': j.finishedAt?.millisecondsSinceEpoch,
        'expiresAt': j.expiresAt?.millisecondsSinceEpoch,
        'platform': j.platform,
      };

  static ManagedJob _fromRow(Map<String, dynamic> r) {
    return ManagedJob(
      id: r['id'] as String,
      hostId: r['hostId'] as String? ?? 'local',
      taskId: r['taskId'] as String?,
      command: r['command'] as String? ?? '',
      description: r['description'] as String? ?? '',
      pid: (r['pid'] as num?)?.toInt(),
      logPath: r['logPath'] as String?,
      exitPath: r['exitPath'] as String?,
      status: ManagedJobStatus.values.asNameMap()[r['status']] ??
          ManagedJobStatus.lost,
      exitCode: (r['exitCode'] as num?)?.toInt(),
      startedAt: DateTime.fromMillisecondsSinceEpoch(
          (r['startedAt'] as num?)?.toInt() ?? 0),
      finishedAt: r['finishedAt'] == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(
              (r['finishedAt'] as num).toInt()),
      expiresAt: r['expiresAt'] == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(
              (r['expiresAt'] as num).toInt()),
      platform: r['platform'] as String? ?? 'posix',
    );
  }
}

// ═══════════════════════════════════════════════════════════
// KnowledgeRulesDao（用户自维护的内部运维规范）
// ═══════════════════════════════════════════════════════════
class KnowledgeRulesDao {
  static List<KnowledgeRule> _cache = [];

  static Future<void> loadCache() async {
    _cache = await getAll();
  }

  /// 同步获取缓存中所有规范条目
  static List<KnowledgeRule> get cached => _cache;

  static Future<List<KnowledgeRule>> getAll() async {
    final rows =
        await DbInit.db.query('knowledge_rules', orderBy: 'createdAt ASC');
    return rows.map(_fromRow).toList();
  }

  /// 对目标主机生效的启用条目
  ///
  /// [hostId] 为空（本机终端、普通聊天）时只返回全局条目。
  static List<KnowledgeRule> effectiveFor(String? hostId) {
    String? group;
    if (hostId != null && hostId.isNotEmpty) {
      group = HostsDao.getCachedById(hostId)?.group;
    }
    return _cache
        .where((r) =>
            r.enabled && r.appliesTo(targetHostId: hostId, targetGroup: group))
        .toList();
  }

  static Future<void> upsert(KnowledgeRule r) async {
    final idx = _cache.indexWhere((e) => e.id == r.id);
    if (idx >= 0) {
      _cache[idx] = r;
    } else {
      _cache.add(r);
    }
    // 与 SettingsDao 同口径：DbInit 未初始化时只写缓存（单测路径），
    // 生产环境 main.dart 已保证 DbInit 先于本 DAO 使用完成初始化
    if (!DbInit.isInitialized) {
      debugPrint('[KnowledgeRulesDao] WARN: DbInit 未初始化，upsert(${r.id}) 仅写缓存');
      return;
    }
    await DbInit.db.insert('knowledge_rules', _toRow(r),
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  static Future<void> delete(String id) async {
    _cache.removeWhere((e) => e.id == id);
    if (!DbInit.isInitialized) {
      debugPrint('[KnowledgeRulesDao] WARN: DbInit 未初始化，delete($id) 仅清缓存');
      return;
    }
    await DbInit.db.delete('knowledge_rules', where: 'id = ?', whereArgs: [id]);
  }

  /// 列名避开 SQL 关键字 group，故用 group_name / host_id
  static Map<String, dynamic> _toRow(KnowledgeRule r) => {
        'id': r.id,
        'title': r.title,
        'content': r.content,
        'commands': r.commands,
        'scope': r.scope.name,
        'group_name': r.group,
        'host_id': r.hostId,
        'strict': r.strict ? 1 : 0,
        'enabled': r.enabled ? 1 : 0,
        'createdAt': r.createdAt.millisecondsSinceEpoch,
        'updatedAt': r.updatedAt.millisecondsSinceEpoch,
      };

  static KnowledgeRule _fromRow(Map<String, dynamic> r) {
    final rule = KnowledgeRule()
      ..id = r['id'] as String
      ..title = r['title'] as String
      ..content = r['content'] as String
      ..commands = (r['commands'] as String?) ?? ''
      ..scope = KnowledgeRuleScope.values.firstWhere(
        (s) => s.name == r['scope'],
        orElse: () => KnowledgeRuleScope.global,
      )
      ..group = r['group_name'] as String?
      ..hostId = r['host_id'] as String?
      ..strict = (r['strict'] as int?) == 1
      ..enabled = (r['enabled'] as int?) == 1
      ..createdAt = DateTime.fromMillisecondsSinceEpoch(r['createdAt'] as int)
      ..updatedAt = DateTime.fromMillisecondsSinceEpoch(r['updatedAt'] as int);
    return rule;
  }
}

// ═══════════════════════════════════════════════════════════
// HostMemoriesDao
// ═══════════════════════════════════════════════════════════
/// 主机记忆的数据访问层。
///
/// 与知识规范不同：记忆需要"按作用域合并 + 排序 + 命中计数"，因此缓存
/// 保留**全部记录**（有效 + 历史 + 过期），注入路径只取有效集。
class HostMemoriesDao {
  static Database? databaseOverride;
  static Database get _db => databaseOverride ?? DbInit.db;

  /// 全量缓存：含历史（superseded）与过期条目。
  /// 规模受 [_retainPerScope] 兜底限制，避免长期使用后无限增长。
  ///
  /// **写入不变量：先库后缓存。** 缓存是库的镜像，任何一条写路径都必须先让
  /// DB 落定（失败即抛给调用方，R8），再改缓存。反过来先改缓存会在写失败时
  /// 留下"界面显示已保存、重开就没了"的假状态，且没有任何修复路径（除了
  /// 重启触发 [loadCache]）。理由与细节见 [upsertVersioned]。
  static List<HostMemory> _cache = [];

  /// 单作用域保留总条数上限（含有效 + 历史 + 过期）。
  ///
  /// 依据：运维事实的"版本"通常个位数（换个发布方式、改个路径），50 条
  /// 足以覆盖半年到一年的演进；超出后优先淘汰最旧的历史/过期条目，
  /// **有效且未过期的版本永不自动删除**。
  static const int _retainPerScope = 50;

  /// 仅供保留上限的回归测试读取（测试要断言"淘汰后 ≤ 上限"，不能自己抄一遍 50）。
  @visibleForTesting
  static int get retainPerScopeForTest => _retainPerScope;

  /// global 作用域的固定 scopeId 占位符。
  static const String globalScopeId = '*';

  static Future<void> loadCache() async {
    final rows = await _db.query('host_memories', orderBy: 'updatedAt DESC');
    _cache = rows.map(_fromRow).toList(growable: true);
  }

  /// 同步获取当前全部缓存（含历史/过期）。
  static List<HostMemory> get cached => List.unmodifiable(_cache);

  static HostMemory? getCachedById(String id) {
    for (final m in _cache) {
      if (m.id == id) return m;
    }
    return null;
  }

  /// 某作用域下未取代的记录（不看有效期；有效期判断交给调用方）。
  static HostMemory? findActiveByKey({
    required HostMemoryScope scope,
    required String scopeId,
    required String memKey,
  }) {
    for (final m in _cache) {
      if (m.scope == scope &&
          m.scopeId == scopeId &&
          m.memKey == memKey &&
          m.supersededBy == null) {
        return m;
      }
    }
    return null;
  }

  /// 取某主机可见的候选：host + 其分组 + global（均为当前有效且未过期）。
  static List<HostMemory> candidatesForHost({
    required String hostId,
    String? group,
  }) {
    final now = DateTime.now();
    return _cache
        .where((m) =>
            m.supersededBy == null &&
            m.isValidAt(now) &&
            ((m.scope == HostMemoryScope.host && m.scopeId == hostId) ||
                (group != null &&
                    m.scope == HostMemoryScope.group &&
                    m.scopeId == group) ||
                (m.scope == HostMemoryScope.global &&
                    m.scopeId == globalScopeId)))
        .toList(growable: false);
  }

  /// 列出某作用域当前有效的记忆（UI 管理用）。
  static List<HostMemory> activeByScope(HostMemoryScope scope, String scopeId) {
    final now = DateTime.now();
    return _cache
        .where((m) =>
            m.scope == scope &&
            m.scopeId == scopeId &&
            m.supersededBy == null &&
            m.isValidAt(now))
        .toList(growable: false);
  }

  /// 写入一条新版本记忆，并处理与既有有效版本的冲突。
  ///
  /// - 同 scope+scopeId+memKey 既有有效记录内容**相同** → NOOP：只刷新
  ///   时间戳并返回既有记录，不产生新版本。
  /// - 内容**不同** → 旧版 supersededBy = 新版 id，再插入新版。
  ///
  /// 设计文档 §4.5 还写了"旧条 `valid_to = now`"，实现有意**不**这么做：
  /// `valid_to` 是"这条事实本身失效"的时间（软删/淡忘靠它，[restore] 能在
  /// 90 天内还原），而"被新版本取代"记在 `supersededBy`。同一件事写两个字段
  /// 会让 restore 无法还原——它拒绝已 superseded 的条目，却要把 valid_to 改回
  /// 原值才能"复活"，而原值此时已被覆盖、无从推断。读取侧
  /// （[findActiveByKey]/注入选择）一律要求 `supersededBy == null`，所以
  /// 少写这一笔不会让被取代的条目漏进注入，行为与文档一致。
  ///
  /// 顺序是"先库后缓存"：缓存是数据库的镜像，任何一步 DB 写失败都必须让
  /// 异常抛给调用方（R8）而缓存保持原样。反过来先改缓存会在写失败时留下
  /// "界面显示已保存、重开就没了"的假状态，而且后续 [findActiveByKey]
  /// 会基于这条不存在的记录继续 supersede。
  ///
  /// supersede 走 `UPDATE ... WHERE supersededBy IS NULL`（以库为准，不是以
  /// 缓存为准），因此 insert 时可能撞上唯一索引的行已全部改为历史版本，
  /// insert 的 `replace` 只可能替换同 id 自身 —— 不会连带删掉另一条有效版本。
  ///
  /// supersede 与插入之间若崩溃，可能留下旧版已标取代而新版未插入；此时
  /// 该 key 会暂时无有效版本，下次写入即可自愈，不会出现"两个有效版本"
  /// （部分唯一索引会拒绝）。
  static Future<HostMemory> upsertVersioned(HostMemory incoming) async {
    final existing = findActiveByKey(
      scope: incoming.scope,
      scopeId: incoming.scopeId,
      memKey: incoming.memKey,
    );

    if (existing != null &&
        HostMemoryRules.contentEquals(existing.content, incoming.content)) {
      final refreshed = existing.copyWith(updatedAt: DateTime.now());
      // 先写库：失败时缓存里那条仍是旧时间戳，不会出现"看起来已刷新"
      await _db.update(
        'host_memories',
        {'updatedAt': refreshed.updatedAt.millisecondsSinceEpoch},
        where: 'id = ?',
        whereArgs: [refreshed.id],
      );
      final idx = _cache.indexWhere((e) => e.id == refreshed.id);
      if (idx >= 0) _cache[idx] = refreshed;
      return refreshed;
    }

    // 以库为准地取代同 key 的其它有效版本（缓存可能落后于库）
    await _db.rawUpdate(
      'UPDATE host_memories SET supersededBy = ? '
      'WHERE scope = ? AND scopeId = ? AND memKey = ? '
      'AND supersededBy IS NULL AND id != ?',
      [
        incoming.id,
        incoming.scope.name,
        incoming.scopeId,
        incoming.memKey,
        incoming.id,
      ],
    );
    for (var i = 0; i < _cache.length; i++) {
      final m = _cache[i];
      if (m.id != incoming.id &&
          m.supersededBy == null &&
          m.scope == incoming.scope &&
          m.scopeId == incoming.scopeId &&
          m.memKey == incoming.memKey) {
        _cache[i] = m.copyWith(supersededBy: incoming.id);
      }
    }

    await _db.insert('host_memories', _toRow(incoming),
        conflictAlgorithm: ConflictAlgorithm.replace);
    final idx = _cache.indexWhere((e) => e.id == incoming.id);
    if (idx >= 0) {
      _cache[idx] = incoming;
    } else {
      _cache.add(incoming);
    }
    await _enforceRetention(incoming.scope, incoming.scopeId);
    return incoming;
  }

  /// 用户显式删除：物理删除单条，并解除指向它的悬空 supersededBy
  /// （把被它取代的历史条目重新视作有效，否则那些历史会永远不可见）。
  static Future<void> delete(String id) async {
    await _db.delete('host_memories', where: 'id = ?', whereArgs: [id]);
    _cache.removeWhere((e) => e.id == id);

    final dangling = _cache
        .where((m) => m.supersededBy == id)
        .map((m) => m.id)
        .toList(growable: false);
    for (final histId in dangling) {
      final idx = _cache.indexWhere((m) => m.id == histId);
      if (idx >= 0) {
        await _db.update('host_memories', {'supersededBy': null},
            where: 'id = ?', whereArgs: [histId]);
        _cache[idx] = _copyWithClearedSupersede(_cache[idx]);
      }
    }
  }

  /// 软删除（AI 的 memory_forget）：置 validTo=now，保留可恢复。
  ///
  /// 原失效时间存进 [HostMemory.forgottenAt]（首写优先）：直接覆盖 validTo
  /// 会让"淡忘一次再恢复"把一条本有 TTL 的事实变成永不过期。
  static Future<void> softForget(String id, {required DateTime now}) async {
    // 先读缓存拿原失效时间（只读，不算改动），再写库，最后改缓存。
    final idx = _cache.indexWhere((m) => m.id == id);
    final originalValidTo =
        idx < 0 ? null : (_cache[idx].forgottenAt ?? _cache[idx].validTo);
    await _db.update(
      'host_memories',
      {
        'validTo': now.millisecondsSinceEpoch,
        if (originalValidTo != null)
          'forgottenAt': originalValidTo.millisecondsSinceEpoch,
      },
      where: 'id = ?',
      whereArgs: [id],
    );
    if (idx >= 0) {
      _cache[idx] =
          _cache[idx].copyWith(validTo: now, forgottenAt: originalValidTo);
    }
  }

  /// 恢复软删除（仅限尚未被 superseded 的条目）：把失效时间还原成淡忘之前
  /// 的原值。原值为 null 表示这条本就不设过期时间。
  static Future<void> restore(String id) async {
    final idx = _cache.indexWhere((m) => m.id == id);
    if (idx < 0 || _cache[idx].supersededBy != null) return;
    final restored = _copyWithClearedForget(_cache[idx]);
    final originalMs = restored.validTo?.millisecondsSinceEpoch;
    await _db.update(
      'host_memories',
      {'validTo': originalMs, 'forgottenAt': null},
      where: 'id = ?',
      whereArgs: [id],
    );
    _cache[idx] = restored;
  }

  /// 批量更新命中计数（注入后异步调用，失败不影响主流程）。
  static Future<void> bumpHits(List<String> ids, {required DateTime now}) async {
    // 允许测试注入 databaseOverride；生产路径 DbInit 必然已初始化。
    if (ids.isEmpty || (databaseOverride == null && !DbInit.isInitialized)) {
      return;
    }
    final idSet = ids.toSet();
    final batch = _db.batch();
    for (final id in ids) {
      batch.rawUpdate(
        'UPDATE host_memories SET hitCount = hitCount + 1, lastUsedAt = ? WHERE id = ?',
        [now.millisecondsSinceEpoch, id],
      );
    }
    await batch.commit(noResult: true);
    // 库落定后再动缓存（先库后缓存）。计数只影响排序权重，丢一次无所谓，
    // 但缓存虚高会在库里其实没涨时把一条从没注入过的记忆顶到前面。
    for (var i = 0; i < _cache.length; i++) {
      if (idSet.contains(_cache[i].id)) {
        _cache[i] = _cache[i].copyWith(
          hitCount: _cache[i].hitCount + 1,
          lastUsedAt: now,
        );
      }
    }
  }

  /// 标记已人工核对（用户编辑或点击确认）：置信度置 1.0。
  static Future<void> markVerified(String id, {required DateTime now}) async {
    await _db.update(
      'host_memories',
      {
        'verifiedAt': now.millisecondsSinceEpoch,
        'confidence': 1.0,
        'updatedAt': now.millisecondsSinceEpoch,
      },
      where: 'id = ?',
      whereArgs: [id],
    );
    final idx = _cache.indexWhere((m) => m.id == id);
    if (idx >= 0) {
      _cache[idx] = _cache[idx].copyWith(verifiedAt: now, confidence: 1.0);
    }
  }

  /// 删除某主机的全部记忆（删除主机时调用）。
  ///
  /// 只删 host 作用域的条目：group/global 行的 `hostId` 是**溯源**字段（记录
  /// "这条组记忆当初是在哪台机器上写下的"），不是所有权。按 hostId 一起删会
  /// 把同组其它主机仍在使用的共享记忆静默删掉 —— 那些主机的注入段落会无故缺
  /// 内容，且用户无从发现。这类行改为清掉溯源字段后保留。
  static Future<void> deleteByHost(String hostId) async {
    await _db.delete('host_memories',
        where: 'scope = ? AND scopeId = ?',
        whereArgs: [HostMemoryScope.host.name, hostId]);
    await _db.update(
      'host_memories',
      {'hostId': null},
      where: 'hostId = ? AND scope != ?',
      whereArgs: [hostId, HostMemoryScope.host.name],
    );
    // 两条 DB 写都落定后，缓存按同一规则重算（先库后缓存）。
    _cache = [
      for (final m in _cache)
        if (!(m.scope == HostMemoryScope.host && m.scopeId == hostId))
          // 该主机的专属记忆：丢弃；group/global 只清溯源字段，条目保留。
          (m.hostId == hostId ? m.copyWith(clearHostId: true) : m),
    ];
  }

  /// 单作用域保留上限兜底：仅淘汰历史/过期条目，有效且未过期的版本保留。
  static Future<void> _enforceRetention(
      HostMemoryScope scope, String scopeId) async {
    final scoped = _cache
        .where((m) => m.scope == scope && m.scopeId == scopeId)
        .toList(growable: false);
    if (scoped.length <= _retainPerScope) return;

    final now = DateTime.now();
    final droppable = scoped
        .where((m) => m.supersededBy != null || m.isExpiredAt(now))
        .toList()
      ..sort((a, b) => a.updatedAt.compareTo(b.updatedAt)); // 最旧在前
    final excess = scoped.length - _retainPerScope;
    for (final m in droppable.take(excess)) {
      await _db.delete('host_memories', where: 'id = ?', whereArgs: [m.id]);
      _cache.removeWhere((e) => e.id == m.id);
    }
  }

  /// 还原淡忘：validTo 回到原值、forgottenAt 清空。
  ///
  /// 不能直接用 `copyWith(clearValidTo: true)` —— 那会把"原本设过 TTL"误写成
  /// "永不过期"。原值就在 forgottenAt 里。
  static HostMemory _copyWithClearedForget(HostMemory m) => m.forgottenAt == null
      ? m.copyWith(clearValidTo: true, clearForgottenAt: true)
      : m.copyWith(validTo: m.forgottenAt, clearForgottenAt: true);

  static HostMemory _copyWithClearedSupersede(HostMemory m) => HostMemory(
        id: m.id,
        scope: m.scope,
        scopeId: m.scopeId,
        hostId: m.hostId,
        kind: m.kind,
        memKey: m.memKey,
        content: m.content,
        source: m.source,
        taskId: m.taskId,
        conversationId: m.conversationId,
        confidence: m.confidence,
        importance: m.importance,
        hitCount: m.hitCount,
        lastUsedAt: m.lastUsedAt,
        verifiedAt: m.verifiedAt,
        supersededBy: null,
        validFrom: m.validFrom,
        validTo: m.validTo,
        forgottenAt: m.forgottenAt,
        createdAt: m.createdAt,
        updatedAt: DateTime.now(),
      );

  static Map<String, dynamic> _toRow(HostMemory m) => {
        'id': m.id,
        'scope': m.scope.name,
        'scopeId': m.scopeId,
        'hostId': m.hostId,
        'kind': m.kind.name,
        'memKey': m.memKey,
        'content': m.content,
        'source': m.source.name,
        'taskId': m.taskId,
        'conversationId': m.conversationId,
        'confidence': m.confidence,
        'importance': m.importance,
        'hitCount': m.hitCount,
        'lastUsedAt': m.lastUsedAt?.millisecondsSinceEpoch,
        'verifiedAt': m.verifiedAt?.millisecondsSinceEpoch,
        'supersededBy': m.supersededBy,
        'validFrom': m.validFrom.millisecondsSinceEpoch,
        'validTo': m.validTo?.millisecondsSinceEpoch,
        'forgottenAt': m.forgottenAt?.millisecondsSinceEpoch,
        'createdAt': m.createdAt.millisecondsSinceEpoch,
        'updatedAt': m.updatedAt.millisecondsSinceEpoch,
      };

  static HostMemory _fromRow(Map<String, dynamic> r) => HostMemory(
        id: r['id'] as String,
        scope: HostMemoryScope.values.firstWhere(
          (s) => s.name == r['scope'],
          orElse: () => HostMemoryScope.host,
        ),
        scopeId: r['scopeId'] as String? ?? '',
        hostId: r['hostId'] as String?,
        kind: HostMemoryKind.parse(r['kind'] as String?),
        memKey: r['memKey'] as String? ?? '',
        content: r['content'] as String? ?? '',
        source: HostMemorySource.parse(r['source'] as String?),
        taskId: r['taskId'] as String?,
        conversationId: r['conversationId'] as String?,
        confidence: (r['confidence'] as num?)?.toDouble() ?? 1.0,
        importance: (r['importance'] as int?) ?? 2,
        hitCount: (r['hitCount'] as int?) ?? 0,
        lastUsedAt: _dt(r['lastUsedAt']),
        verifiedAt: _dt(r['verifiedAt']),
        supersededBy: r['supersededBy'] as String?,
        validFrom: _dt(r['validFrom']) ?? DateTime.now(),
        validTo: _dt(r['validTo']),
        forgottenAt: _dt(r['forgottenAt']),
        createdAt: _dt(r['createdAt']) ?? DateTime.now(),
        updatedAt: _dt(r['updatedAt']) ?? DateTime.now(),
      );

  static DateTime? _dt(Object? v) => v == null
      ? null
      : DateTime.fromMillisecondsSinceEpoch((v as num).toInt());
}

// ═══════════════════════════════════════════════════════════
// HostDraftsDao
// ═══════════════════════════════════════════════════════════
/// 连接草案的数据访问层。
///
/// 草案只是"预填编辑页的中转数据"，不参与运行时（编排/执行/注入），
/// 缓存只保留待处理草案。
class HostDraftsDao {
  static Database? databaseOverride;
  static Database get _db => databaseOverride ?? DbInit.db;

  static List<HostDraft> _cache = [];

  /// 待处理草案缓存上限。
  ///
  /// 依据：待处理草案是临时态，用户要么很快处理要么丢弃；50 条足以覆盖
  /// "批量加十台"的规模，又不让失效草案长期占内存。
  static const int cacheLimit = 50;

  static Future<void> loadCache() async {
    final rows = await _db.query('host_drafts',
        where: 'status = ?',
        whereArgs: [HostDraftStatus.pending.name],
        orderBy: 'createdAt DESC',
        limit: cacheLimit);
    _cache = rows.map(_fromRow).toList(growable: true);
  }

  static List<HostDraft> get cached => List.unmodifiable(_cache);

  static HostDraft? getCachedById(String id) {
    for (final d in _cache) {
      if (d.id == id) return d;
    }
    return null;
  }

  static Future<List<HostDraft>> getPending() async {
    final rows = await _db.query('host_drafts',
        where: 'status = ?',
        whereArgs: [HostDraftStatus.pending.name],
        orderBy: 'createdAt DESC',
        limit: cacheLimit);
    return rows.map(_fromRow).toList(growable: false);
  }

  static Future<void> upsert(HostDraft d) async {
    final idx = _cache.indexWhere((e) => e.id == d.id);
    if (d.status == HostDraftStatus.pending) {
      if (idx >= 0) {
        _cache[idx] = d;
      } else {
        _cache.insert(0, d);
        if (_cache.length > cacheLimit) _cache.removeLast();
      }
    } else if (idx >= 0) {
      _cache.removeAt(idx);
    }
    await _db.insert('host_drafts', _toRow(d),
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  static Future<void> updateStatus(
    String id,
    HostDraftStatus status, {
    DateTime? decidedAt,
  }) async {
    final now = decidedAt ?? DateTime.now();
    final idx = _cache.indexWhere((e) => e.id == id);
    if (idx >= 0) {
      if (status == HostDraftStatus.pending) {
        _cache[idx] = _cache[idx].copyWith(status: status, decidedAt: now);
      } else {
        _cache.removeAt(idx);
      }
    }
    await _db.update(
      'host_drafts',
      {'status': status.name, 'decidedAt': now.millisecondsSinceEpoch},
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  /// 把超过 [maxAge] 仍未处理的待处理草案标记为 expired。
  ///
  /// 依据：草案是任务产物，任务结束很久后用户不会再回来点它；过期不物理
  /// 删除，便于追溯"曾经起草过什么"。
  static Future<int> expireStale({
    Duration maxAge = const Duration(days: 7),
    DateTime? now,
  }) async {
    final cutoff = (now ?? DateTime.now()).subtract(maxAge);
    final stale = _cache
        .where((d) =>
            d.status == HostDraftStatus.pending && d.createdAt.isBefore(cutoff))
        .map((d) => d.id)
        .toList(growable: false);
    for (final id in stale) {
      await updateStatus(id, HostDraftStatus.expired, decidedAt: cutoff);
    }
    return stale.length;
  }

  static Map<String, dynamic> _toRow(HostDraft d) => {
        'id': d.id,
        'name': d.name,
        'host': d.host,
        'port': d.port,
        'username': d.username,
        'authType': d.authType,
        'groupName': d.groupName,
        'tagColor': d.tagColor,
        'jumpHost': d.jumpHost,
        'jumpPort': d.jumpPort,
        'jumpUsername': d.jumpUsername,
        'jumpAuthType': d.jumpAuthType,
        'roleHint': d.roleHint,
        'notes': d.notes,
        'rationale': d.rationale,
        'sourceTaskId': d.sourceTaskId,
        'sourceConversationId': d.sourceConversationId,
        'status': d.status.name,
        'createdAt': d.createdAt.millisecondsSinceEpoch,
        'decidedAt': d.decidedAt?.millisecondsSinceEpoch,
      };

  static HostDraft _fromRow(Map<String, dynamic> r) => HostDraft(
        id: r['id'] as String,
        name: r['name'] as String? ?? '',
        host: r['host'] as String? ?? '',
        port: (r['port'] as int?) ?? 22,
        username: r['username'] as String? ?? '',
        authType: r['authType'] as String? ?? 'password',
        groupName: r['groupName'] as String?,
        tagColor: r['tagColor'] as String?,
        jumpHost: r['jumpHost'] as String?,
        jumpPort: (r['jumpPort'] as int?) ?? 22,
        jumpUsername: r['jumpUsername'] as String?,
        jumpAuthType: r['jumpAuthType'] as String?,
        roleHint: r['roleHint'] as String?,
        notes: r['notes'] as String?,
        rationale: r['rationale'] as String? ?? '',
        sourceTaskId: r['sourceTaskId'] as String?,
        sourceConversationId: r['sourceConversationId'] as String?,
        status: HostDraftStatus.parse(r['status'] as String?),
        createdAt: DateTime.fromMillisecondsSinceEpoch(r['createdAt'] as int),
        decidedAt: r['decidedAt'] == null
            ? null
            : DateTime.fromMillisecondsSinceEpoch(
                (r['decidedAt'] as num).toInt()),
      );
}

// ═══════════════════════════════════════════════════════════
// RunbookDraftsDao
// ═══════════════════════════════════════════════════════════
/// 工作流草案数据访问层。
///
/// 草案由 AI 起草、用户在面板确认后才写入 [runbooks]；未确认前不占用模板库。
/// 缓存只保留待处理草案（与 [HostDraftsDao] 同构）。
class RunbookDraftsDao {
  static Database? databaseOverride;
  static Database get _db => databaseOverride ?? DbInit.db;

  static List<RunbookDraft> _cache = [];

  /// 待处理草案缓存上限（依据同 HostDraftsDao：一次性起草不会很多，
  /// 50 条覆盖"一次任务沉淀多套流程"的极端情况）。
  static const int cacheLimit = 50;

  static Future<void> loadCache() async {
    final rows = await _db.query('runbook_drafts',
        where: 'status = ?',
        whereArgs: [RunbookDraftStatus.pending.name],
        orderBy: 'createdAt DESC',
        limit: cacheLimit);
    _cache = rows.map(_fromRow).toList(growable: true);
  }

  static List<RunbookDraft> get cached => List.unmodifiable(_cache);

  static RunbookDraft? getCachedById(String id) {
    for (final d in _cache) {
      if (d.id == id) return d;
    }
    return null;
  }

  static Future<List<RunbookDraft>> getPending() async {
    final rows = await _db.query('runbook_drafts',
        where: 'status = ?',
        whereArgs: [RunbookDraftStatus.pending.name],
        orderBy: 'createdAt DESC',
        limit: cacheLimit);
    return rows.map(_fromRow).toList(growable: false);
  }

  static Future<void> upsert(RunbookDraft d) async {
    final idx = _cache.indexWhere((e) => e.id == d.id);
    if (d.status == RunbookDraftStatus.pending) {
      if (idx >= 0) {
        _cache[idx] = d;
      } else {
        _cache.insert(0, d);
        if (_cache.length > cacheLimit) _cache.removeLast();
      }
    } else if (idx >= 0) {
      _cache.removeAt(idx);
    }
    await _db.insert('runbook_drafts', _toRow(d),
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  static Future<void> updateStatus(
    String id,
    RunbookDraftStatus status, {
    DateTime? decidedAt,
  }) async {
    final now = decidedAt ?? DateTime.now();
    final idx = _cache.indexWhere((e) => e.id == id);
    if (idx >= 0) {
      if (status == RunbookDraftStatus.pending) {
        _cache[idx] = _cache[idx].copyWith(status: status, decidedAt: now);
      } else {
        _cache.removeAt(idx);
      }
    }
    await _db.update(
      'runbook_drafts',
      {'status': status.name, 'decidedAt': now.millisecondsSinceEpoch},
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  /// 过期清理（依据同 HostDraftsDao.expireStale）。
  static Future<int> expireStale({
    Duration maxAge = const Duration(days: 7),
    DateTime? now,
  }) async {
    final cutoff = (now ?? DateTime.now()).subtract(maxAge);
    final stale = _cache
        .where((d) =>
            d.status == RunbookDraftStatus.pending &&
            d.createdAt.isBefore(cutoff))
        .map((d) => d.id)
        .toList(growable: false);
    for (final id in stale) {
      await updateStatus(id, RunbookDraftStatus.expired, decidedAt: cutoff);
    }
    return stale.length;
  }

  static Map<String, dynamic> _toRow(RunbookDraft d) => {
        'id': d.id,
        'name': d.name,
        'icon': d.icon,
        'description': d.description,
        'type': d.type.name,
        'category': d.category.name,
        'content': d.content,
        'rationale': d.rationale,
        'sourceTaskId': d.sourceTaskId,
        'sourceConversationId': d.sourceConversationId,
        'status': d.status.name,
        'createdAt': d.createdAt.millisecondsSinceEpoch,
        'decidedAt': d.decidedAt?.millisecondsSinceEpoch,
      };

  static RunbookDraft _fromRow(Map<String, dynamic> r) => RunbookDraft(
        id: r['id'] as String,
        name: r['name'] as String? ?? '',
        icon: r['icon'] as String? ?? '📋',
        description: r['description'] as String?,
        type: RunbookType.values.firstWhere(
          (t) => t.name == r['type'],
          orElse: () => RunbookType.agent,
        ),
        category: RunbookCategory.values.firstWhere(
          (c) => c.name == r['category'],
          orElse: () => RunbookCategory.custom,
        ),
        content: r['content'] as String? ?? '',
        rationale: r['rationale'] as String? ?? '',
        sourceTaskId: r['sourceTaskId'] as String?,
        sourceConversationId: r['sourceConversationId'] as String?,
        status: RunbookDraftStatus.parse(r['status'] as String?),
        createdAt: DateTime.fromMillisecondsSinceEpoch(r['createdAt'] as int),
        decidedAt: r['decidedAt'] == null
            ? null
            : DateTime.fromMillisecondsSinceEpoch(
                (r['decidedAt'] as num).toInt()),
      );
}
