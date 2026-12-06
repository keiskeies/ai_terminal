import 'agent_tool.dart' show ToolKind;

/// 可逆性等级。
///
/// 为什么不是布尔：用户按"批准"时的心理状态完全取决于"这条操作退得回去吗"。
/// 笼统的"可回滚/不可回滚"会把"能重装回去"和"能逐字节还原"混为一谈，
/// 也会把"我们不知道"和"确定回不去"混为一谈 —— 后者更危险，因为
/// 假确定性会让用户放弃手动备份。
enum Reversibility {
  /// 有完整备份，可原样恢复（本机文件回收区、覆盖前自动备份的配置）
  full,

  /// 可恢复到等价状态，但不是原样（apt install → remove、服务状态回设）
  partial,

  /// 确定不可逆（无备份的覆盖、批量删除、重启、任意外部代码）
  none,

  /// 无法判定 —— **必须显式告知**，不得静默当作 [none]。
  /// "我们不知道"和"我们确定回不去"是两件不同的事。
  unknown,
}

/// 工具的能力矩阵。
///
/// ## 为什么取代单轴 [ToolKind]
///
/// 权限体系实际要回答**四个正交问题**：
///
///   Q1 只读档是否放行？       （能不能把数据发出去）
///   Q2 执行前是否必须确认？    （用户知不知情）
///   Q3 是否工具级补记台账？    （事后能不能查）
///   Q4 可逆性如何？           （出错能不能退）
///
/// 一个枚举值最多承载一个维度。`read → write → destructive` 恰好同向变化，
/// 所以看起来能用一个 kind 表示；但 `network` 与 `orchestration` 一加进来，
/// 单轴假设就崩了 —— 而代码里的默认值推导是按"越来越危险"这条轴写的，
/// 于是 `orchestration` 掉进了最宽松的分支（不确认、不记账、不拦截）。
///
/// 这不是漏写 if，是模型表达力不足。把四个问题拆开，各自显式回答。
///
/// ## recordsChange 的精确语义
///
/// 它**不是**"这个工具会产生变更"，而是"是否为该工具补一条**文件类**
/// 台账"（引擎的 `_recordToolFileChange` 会强制 `ChangeType.fileOperation`
/// 并从 `args.hostId` 取主机）。
///
/// 所以 `orchestration` 必须是 `false`：`exec_batch` 没有 `hostId` 参数，
/// 强行置 true 会让它被记成"在 local 上做了一次文件变更"。批量命令的台账
/// 由 `MultiHostExecutor` 逐台写入（每台一条，hostId 真实），这条路才是对的。
class ToolCapabilities {
  /// 只读权限档下是否拦截（true = 拦，false = 放行）
  final bool blocksInReadOnly;

  /// 执行前是否必须经用户确认（再由权限档位决定要不要真的问）
  final bool requiresConfirm;

  /// 是否由引擎补记**文件类**变更台账，见类文档
  final bool recordsChange;

  /// 可逆性等级
  final Reversibility reversibility;

  const ToolCapabilities({
    required this.blocksInReadOnly,
    required this.requiresConfirm,
    required this.recordsChange,
    required this.reversibility,
  });

  ToolCapabilities copyWith({
    bool? blocksInReadOnly,
    bool? requiresConfirm,
    bool? recordsChange,
    Reversibility? reversibility,
  }) =>
      ToolCapabilities(
        blocksInReadOnly: blocksInReadOnly ?? this.blocksInReadOnly,
        requiresConfirm: requiresConfirm ?? this.requiresConfirm,
        recordsChange: recordsChange ?? this.recordsChange,
        reversibility: reversibility ?? this.reversibility,
      );

  /// 各 kind 的默认矩阵 —— **集中在这一处**。
  ///
  /// 加新 kind 时编译器会强制在这里表态（switch 穷尽性检查），不可能再
  /// "忘了写一个分支于是掉进最宽松的默认值"。这是本次重构最主要的收益。
  factory ToolCapabilities.forKind(ToolKind kind) => switch (kind) {
        // 只读：放行、不确认、不记账、无可回滚的变更
        ToolKind.read => const ToolCapabilities(
            blocksInReadOnly: false,
            requiresConfirm: false,
            recordsChange: false,
            reversibility: Reversibility.none,
          ),
        // 外联：只读档拦（防止把本地数据发出去）、不确认、不记账
        ToolKind.network => const ToolCapabilities(
            blocksInReadOnly: true,
            requiresConfirm: false,
            recordsChange: false,
            reversibility: Reversibility.none,
          ),
        // 写入：默认必须确认。可逆性默认 unknown ——
        // 有备份的工具（file_write 等）会显式覆写为 full，
        // 覆盖且不备份的（sftp_upload 等）会覆写为 none。
        ToolKind.write => const ToolCapabilities(
            blocksInReadOnly: true,
            requiresConfirm: true,
            recordsChange: true,
            reversibility: Reversibility.unknown,
          ),
        // 破坏性：必须确认，确定不可逆（具体的回收区类工具会覆写为 full）
        ToolKind.destructive => const ToolCapabilities(
            blocksInReadOnly: true,
            requiresConfirm: true,
            recordsChange: true,
            reversibility: Reversibility.none,
          ),
        // 编排：打到多台主机。必须确认 —— 一次批准 = N 台同时改。
        // recordsChange 保持 false，原因见类文档。
        ToolKind.orchestration => const ToolCapabilities(
            blocksInReadOnly: true,
            requiresConfirm: true,
            recordsChange: false,
            reversibility: Reversibility.unknown,
          ),
      };

  @override
  String toString() => 'ToolCapabilities(readOnlyBlocked=$blocksInReadOnly, '
      'confirm=$requiresConfirm, ledger=$recordsChange, '
      'rev=$reversibility)';
}
