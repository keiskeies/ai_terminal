import 'agent_logger.dart';
import 'daos.dart';
import 'host_memory_rules.dart';

/// 主机记忆注入服务 —— 负责把 `host_memories` 拼成 system prompt 段落，
/// 并回写命中计数。
///
/// 与 `RulesInjection` 并列但独立：规范是"必须遵守的约束"，记忆是"沉淀的
/// 事实"。两者混在一个函数里会让预算互相挤占，也难以分别关闭/调试。
///
/// 本服务刻意做成**无引擎状态**：入参只有 hostId 与当前分组，便于单测与
/// 在无 executor 的场景（如纯问答）复用。取数走 DAO 的同步缓存，不产生
/// await，因此可在 `_buildSystemPrompt` 里直接调用（该函数是同步的）。
class HostMemoryInjection {
  const HostMemoryInjection._();

  /// 设置页可调的注入字符预算区间。
  ///
  /// 下界 800：低于此值连 3-4 条 role/deployment 都放不下，等于把注入关掉；
  /// 上界 6000：再高会挤占画像与规范段落，提示词重心从"当前任务"偏移到
  /// "历史事实"。超出区间视为误配，回落到 [HostMemoryRules.injectionCharBudget]。
  static const int minBudget = 800;
  static const int maxBudget = 6000;

  /// 构造注入段落。返回空字符串表示当前主机没有任何可用记忆。
  ///
  /// [group] 用于合并 group 作用域；由调用方从 HostConfig.group 解析后传入。
  static String build({
    required String hostId,
    String? group,
    DateTime? now,
  }) {
    final t = now ?? DateTime.now();
    final candidates =
        HostMemoriesDao.candidatesForHost(hostId: hostId, group: group);
    if (candidates.isEmpty) return '';

    final selected = HostMemoryRules.selectForInjection(candidates,
        now: t, charBudget: _charBudgetFromSettings());
    if (selected.isEmpty) return '';

    // 命中计数异步回写：注入是每轮都发生的热路径，不能让一次 DB 写拖慢
    // 任务启动；失败也不影响本轮提示词的正确性（下一次仍会注入）。
    _bumpAsync(selected.map((m) => m.id).toList(growable: false), t);

    return HostMemoryRules.buildInjectionBlock(
      selected,
      totalActive: candidates.length,
    );
  }

  static int _charBudgetFromSettings() {
    final raw = SettingsDao.getCached('hostMemoryInjectBudget');
    if (raw is num) {
      final v = raw.toInt();
      if (v >= minBudget && v <= maxBudget) return v;
    }
    return HostMemoryRules.injectionCharBudget;
  }

  static void _bumpAsync(List<String> ids, DateTime now) {
    if (ids.isEmpty) return;
    // 不 await：注入路径同步执行；计数丢失是可接受的（只影响排序权重）。
    HostMemoriesDao.bumpHits(ids, now: now).catchError((Object e) {
      agentLogger.debug('HostMemory', '命中计数回写失败(已忽略): $e');
    });
  }
}