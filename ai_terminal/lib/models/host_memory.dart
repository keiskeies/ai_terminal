/// 主机记忆的作用域 —— 与 [KnowledgeRuleScope] 语义对齐，但独立枚举，
/// 避免两套体系日后演化（知识规范 vs 记忆沉淀）互相牵制。
///
/// 合并顺序固定为 host → group → global；同 memKey 时子作用域覆盖父作用域。
enum HostMemoryScope {
  /// 单台主机（hostId）
  host,

  /// 主机组（HostConfig.group）
  group,

  /// 全局（跨主机）
  global,
}

/// 记忆种类 —— 每种回答一个不同的运维问题，决定默认重要度、默认有效期
/// 与"是否允许 AI 自动写入"。
///
/// 拆开 kind 而不是用一个自由文本 tag：注入排序、默认 TTL、自动抽取的
/// 可信度阈值都按 kind 分支；若只有自由文本，这些策略只能靠字符串匹配，
/// 加一种记忆就会牵动所有分支。
enum HostMemoryKind {
  /// 机器角色 / 环境（生产 web、测试库、跳板机）
  role,

  /// 部署信息（产物目录、发布命令、回滚方式、systemd 单元名）
  deployment,

  /// 承载的业务 / 项目（负责什么服务、代码仓库在哪）
  project,

  /// 依赖拓扑（上游网关、下游数据库）
  topology,

  /// 本机操作约定（只改 conf.d、日志在哪）—— 典型应晋升为知识规范
  convention,

  /// 事故 / 坑（某次故障的根因与特征）
  incident,

  /// 其他一次性事实（运行时版本、需要 sudo -E 等）
  fact,

  /// 用户对该机器的偏好（调试时先看日志再重启）
  preference;

  /// 默认重要度（1 低 / 2 中 / 3 高）。
  ///
  /// 依据：角色/部署/项目/拓扑决定"命令对不对"，错了会直接改错机器，
  /// 必须常驻；约定/事故/偏好是辅助判断，允许被预算挤掉；一次性事实
  /// 优先级最低。这个分层来自运维实际：没人会因为"这台跑 Docker 24.0"
  /// 判断失误而改错生产，但会因为"这是生产库"判断失误而误删。
  int get defaultImportance => switch (this) {
        HostMemoryKind.role => 3,
        HostMemoryKind.deployment => 3,
        HostMemoryKind.project => 3,
        HostMemoryKind.topology => 3,
        HostMemoryKind.convention => 2,
        HostMemoryKind.incident => 2,
        HostMemoryKind.preference => 2,
        HostMemoryKind.fact => 1,
      };

  /// 默认有效期（天）。null = 不过期。
  ///
  /// 依据：只有会随环境自然漂移的事实才设 TTL。角色/部署/项目/约定/
  /// 偏好是人类意图，不会自己过期；拓扑/事故/一次性事实会随时间失真，
  /// 保留但停止注入。
  int? get defaultTtlDays => switch (this) {
        HostMemoryKind.topology => 90,
        HostMemoryKind.incident => 180,
        HostMemoryKind.fact => 365,
        HostMemoryKind.role ||
        HostMemoryKind.deployment ||
        HostMemoryKind.project ||
        HostMemoryKind.convention ||
        HostMemoryKind.preference =>
          null,
      };

  /// 是否允许 AI 自动写入（含任务结束的自动抽取与 memory_remember）。
  ///
  /// convention / preference 只能由用户产生：它们是"应该怎么做"的约束，
  /// 让模型自己写等于让它给自己立规矩，容易把一次性经验固化成永久约束
  /// （Windsurf 官方也明确建议持久约束走 rules 而非自动记忆）。
  bool get aiWritable => switch (this) {
        HostMemoryKind.convention => false,
        HostMemoryKind.preference => false,
        _ => true,
      };

  /// 注入排序的 kind 权重：角色/部署/项目/拓扑这类"决定动作对错"的
  /// 事实加分，其余不加。数值与 [defaultImportance] 同向但正交——
  /// importance 可被用户改，kindWeight 是种类固有属性。
  int get injectionWeight => switch (this) {
        HostMemoryKind.role => 20,
        HostMemoryKind.deployment => 20,
        HostMemoryKind.project => 20,
        HostMemoryKind.topology => 20,
        _ => 0,
      };

  /// 解析失败时回退到 [fact]（最保守：低重要度、会过期、不加权）。
  static HostMemoryKind parse(String? raw, {HostMemoryKind fallback = HostMemoryKind.fact}) {
    final v = (raw ?? '').trim().toLowerCase();
    for (final k in HostMemoryKind.values) {
      if (k.name == v) return k;
    }
    return fallback;
  }
}

/// 记忆来源 —— 审计与"晋升为规范"的判断依据。
enum HostMemorySource {
  /// 模型在任务中通过 memory_remember 写入
  agent,

  /// 任务结束自动抽取，用户勾选后写入
  task,

  /// 用户在 UI 手动添加/编辑
  user,

  /// 从 ssh config / 迁移等外部数据导入
  import;

  static HostMemorySource parse(String? raw) {
    final v = (raw ?? '').trim().toLowerCase();
    for (final s in HostMemorySource.values) {
      if (s.name == v) return s;
    }
    return HostMemorySource.agent;
  }
}

/// 一条主机记忆。
///
/// 关键语义：
/// - [memKey] 是"这条事实讲的是哪件事"，[content] 是"它现在怎么说"。
///   同一作用域下同 key 只能有一条当前有效版本，旧版通过
///   [supersededBy] 指向新版并置 [validTo]，从而支持"事实演进"而不是
///   "积累一堆互相矛盾的记忆"。
/// - 过期（[validTo] 已到 [HostMemory.kind] 的 TTL）不物理删除，只停止注入，
///   保留可查——三个月前的拓扑可能是排查历史故障的关键线索。
class HostMemory {
  final String id;

  final HostMemoryScope scope;

  /// scope 对应的归属：hostId / groupName / '*'
  final String scopeId;

  /// 溯源用 hostId；group/global 作用域也尽量带上写入时所在主机
  final String? hostId;

  final HostMemoryKind kind;

  /// 归一化键（snake_case），冲突消解的依据
  final String memKey;

  final String content;

  final HostMemorySource source;

  final String? taskId;
  final String? conversationId;

  /// 置信度 0..1。用户写入恒为 1.0；自动抽取低于阈值时标记待复核。
  final double confidence;

  /// 1..3，与 [HostMemoryKind.defaultImportance] 默认一致，可被用户调整
  final int importance;

  /// 注入命中次数（用于让常用事实自然上浮）
  final int hitCount;
  final DateTime? lastUsedAt;

  /// 用户确认过的时间；非空表示已人工核对
  final DateTime? verifiedAt;

  /// 被哪条记忆取代（软删除指针）
  final String? supersededBy;

  final DateTime validFrom;

  /// 事实失效时间；null 表示未失效
  final DateTime? validTo;

  /// 被淡忘（HostMemoriesDao.softForget）之前的原失效时间。
  ///
  /// 软删复用 [validTo]（置为 now）来停止注入，代价是原 TTL 会被覆盖。
  /// 恢复时把这里写回 [validTo]，否则"淡忘一次再恢复"等于给一条本有保质期
  /// 的事实续成永不过期。null 表示当前未被淡忘。
  final DateTime? forgottenAt;

  final DateTime createdAt;
  final DateTime updatedAt;

  const HostMemory({
    required this.id,
    required this.scope,
    required this.scopeId,
    this.hostId,
    required this.kind,
    required this.memKey,
    required this.content,
    required this.source,
    this.taskId,
    this.conversationId,
    this.confidence = 1.0,
    this.importance = 2,
    this.hitCount = 0,
    this.lastUsedAt,
    this.verifiedAt,
    this.supersededBy,
    required this.validFrom,
    this.validTo,
    this.forgottenAt,
    required this.createdAt,
    required this.updatedAt,
  });

  /// 是否在给定时刻仍有效（未被取代、未过期、且已被用户或高可信来源确认）
  bool isValidAt(DateTime now) {
    if (supersededBy != null) return false;
    final to = validTo;
    if (to != null && !to.isAfter(now)) return false;
    return true;
  }

  /// 是否被当前时间判定为已过期（用于 UI 分区显示，不参与注入）
  bool isExpiredAt(DateTime now) {
    final to = validTo;
    return to != null && !to.isAfter(now);
  }

  HostMemory copyWith({
    String? scopeId,
    String? hostId,
    HostMemoryKind? kind,
    String? memKey,
    String? content,
    HostMemorySource? source,
    String? taskId,
    String? conversationId,
    double? confidence,
    int? importance,
    int? hitCount,
    DateTime? lastUsedAt,
    DateTime? verifiedAt,
    String? supersededBy,
    DateTime? validFrom,
    DateTime? validTo,
    DateTime? forgottenAt,
    DateTime? updatedAt,
    /// 显式清空 validTo（"不过期"）。nullable 字段用 `x ?? this.x` 无法清空，
    /// 恢复软删（restore）必须靠这个标志，否则会保留旧的失效时间。
    bool clearValidTo = false,
    /// 显式清空 forgottenAt（恢复淡忘后原失效时间已还原，指针应随之清除）。
    bool clearForgottenAt = false,
    /// 显式清空溯源 hostId（删除主机时保留 group/global 共享条目用）。
    bool clearHostId = false,
  }) {
    return HostMemory(
      id: id,
      scope: scope,
      scopeId: scopeId ?? this.scopeId,
      hostId: clearHostId ? null : (hostId ?? this.hostId),
      kind: kind ?? this.kind,
      memKey: memKey ?? this.memKey,
      content: content ?? this.content,
      source: source ?? this.source,
      taskId: taskId ?? this.taskId,
      conversationId: conversationId ?? this.conversationId,
      confidence: confidence ?? this.confidence,
      importance: importance ?? this.importance,
      hitCount: hitCount ?? this.hitCount,
      lastUsedAt: lastUsedAt ?? this.lastUsedAt,
      verifiedAt: verifiedAt ?? this.verifiedAt,
      supersededBy: supersededBy ?? this.supersededBy,
      validFrom: validFrom ?? this.validFrom,
      validTo: clearValidTo ? null : (validTo ?? this.validTo),
      forgottenAt: clearForgottenAt ? null : (forgottenAt ?? this.forgottenAt),
      createdAt: createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }
}