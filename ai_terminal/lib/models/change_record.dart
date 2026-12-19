/// 变更记录类型
enum ChangeType {
  install, // 安装软件
  uninstall, // 卸载软件
  modifyConfig, // 修改配置文件
  startService, // 启动服务
  stopService, // 停止服务
  restartService, // 重启服务
  fileOperation, // 文件操作（cp/mv/rm）
  permission, // 权限修改
  other, // 其他修改
}

/// 变更来源（[ChangeRecord.source]）的保留取值。
///
/// 文件工具的 source 直接是工具名（如 `file_patch`、`local_file_delete`），
/// 与这里三个命令级来源区分开。写入点与解释层都引用这份常量，避免各自
/// 手写字符串导致口径漂移。
abstract final class ChangeRecordSource {
  /// Agent 引擎的 shell 命令（`agent_engine.dart`）
  static const String shell = 'shell';

  /// 工作流模板执行（`workflow_tools.dart`）
  static const String runbook = 'runbook';

  /// 多机批量执行（`multi_host_executor.dart`）
  static const String batch = 'batch';

  /// 命令级来源集合（其余非空 source 视为文件工具名）
  static const Set<String> commandSources = {shell, runbook, batch};

  /// 是否为命令级来源（shell / runbook / batch）
  static bool isCommandSource(String? source) =>
      source != null && commandSources.contains(source);

  /// 是否为文件工具来源（非空且不属于命令级来源）
  static bool isToolSource(String? source) =>
      source != null && source.isNotEmpty && !commandSources.contains(source);
}

/// 一条变更的回滚结果。
///
/// 为什么不是单个 bool：任务级回滚里"跳过（不可逆 / 被手工改过）"、
/// "前序失败未处理"与"尝试了但失败"是三种不同事实。压成一个 `rolledBack`
/// 会把跳过说成回滚成功（撒谎），或把失败与未处理混成同一种状态（用户
/// 不知道该重试还是该手工处理）。
enum ChangeRollbackStatus {
  /// 未尝试回滚（默认）
  none,

  /// 已撤销 / 已还原
  success,

  /// 尝试了但失败（原因见 [ChangeRecord.rollbackError]）
  failed,

  /// 任务回滚时跳过：目标之后被用户手工改过，不覆盖人的操作
  skippedUserModified,

  /// 任务回滚时跳过：该记录没有可用的回滚方式
  skippedIrreversible,

  /// 任务回滚因前序失败即停，这一步尚未处理（用户可重试）
  notProcessed,
}

/// 变更台账记录 — 每次执行修改性命令时记录
class ChangeRecord {
  String id;

  String hostId;

  String command;

  ChangeType type;

  /// 回滚命令（如有）
  String? rollbackCommand;

  /// 回滚说明（旧字段，保留兼容；UI 改为渲染结构化字段后不再依赖它）
  String? rollbackDescription;

  /// 本机文件还原：备份/回收区里的源路径
  ///
  /// 与 [rollbackCommand] 互斥使用。回滚命令是丢给当前会话 executor 执行的，
  /// 而本机文件变更发生在跑 App 的这台机器上 —— 在 SSH 会话里用 `mv` 还原
  /// 会把命令打到远端，改错机器。所以本机还原必须走 Dart 文件 I/O，
  /// 由 [localRestoreTo] 指明放回哪里。
  String? localRestoreFrom;

  /// 本机文件还原：要放回的原路径
  String? localRestoreTo;

  /// 变更来源：`shell` / `runbook` / `batch` / 文件工具名；null = 旧记录
  ///
  /// 解释层据此判断该走命令剖析还是工具影响文案，不拿展示串反推工具名。
  String? source;

  /// 作用对象（路径 / 服务 / 包名），最多 10 项、每项 ≤ 200 字符
  List<String>? targets;

  /// 命令退出码（仅 shell / 工作流 / 批量；文件工具为 null）
  int? exitCode;

  /// 执行耗时毫秒
  int? durationMs;

  /// 脱敏后的输出摘要（尾部，≤ 400 字符）
  String? outputExcerpt;

  /// 文件补丁新增行数（`file_patch` / `local_file_patch`）
  int? diffAdditions;

  /// 文件补丁删除行数
  int? diffDeletions;

  /// 回滚结果；null 等价于 [ChangeRollbackStatus.none]（旧记录 / 未尝试）
  ChangeRollbackStatus? rollbackStatus;

  /// 回滚判定 / 执行时间（success / failed / skipped* / notProcessed 都写）
  DateTime? rollbackAt;

  /// 失败原因（脱敏截断，≤ 300 字符）；仅 [ChangeRollbackStatus.failed] 使用
  String? rollbackError;

  /// 是否可回滚（有远程回滚命令，或有本机还原对）
  bool get isRollbackable {
    if (rollbackCommand?.trim().isNotEmpty ?? false) return true;
    return (localRestoreFrom?.isNotEmpty ?? false) &&
        (localRestoreTo?.isNotEmpty ?? false);
  }

  /// 本机还原对（供 UI 显示"从回收区移回 X"）
  bool get isLocalFileRestore =>
      (localRestoreFrom?.isNotEmpty ?? false) &&
      (localRestoreTo?.isNotEmpty ?? false);

  /// UI 提示文案：本机还原没有"回滚命令"可展示，显示还原目标
  String get rollbackHint =>
      isLocalFileRestore ? '还原本机文件 → $localRestoreTo' : (rollbackCommand ?? '');

  /// 执行时间
  DateTime timestamp;

  /// 执行是否成功
  bool success;

  /// 执行用户（从 HostConfig.username 推断）
  String? username;

  /// 会话 ID（关联到具体会话）
  String? conversationId;

  /// 是否已回滚 —— [effectiveRollbackStatus] == success 的兼容镜像。
  ///
  /// 旧库与新写入路径都保证两者一致（见 DAO 与 ChangeRecordService）。
  /// 读路径请优先用 [effectiveRollbackStatus]。
  bool rolledBack;

  /// 产生该变更的 Agent 任务 id（WP2：台账按任务分组）
  String? taskId;

  /// 该变更所属的任务级 checkpoint（WP2）
  String? checkpointId;

  /// 该变更对应的变更计划（WP1）
  String? planId;

  ChangeRecord({
    required this.id,
    required this.hostId,
    required this.command,
    required this.type,
    this.rollbackCommand,
    this.rollbackDescription,
    this.localRestoreFrom,
    this.localRestoreTo,
    this.source,
    this.targets,
    this.exitCode,
    this.durationMs,
    this.outputExcerpt,
    this.diffAdditions,
    this.diffDeletions,
    this.rollbackStatus,
    this.rollbackAt,
    this.rollbackError,
    required this.timestamp,
    required this.success,
    this.username,
    this.conversationId,
    bool rolledBack = false,
    this.taskId,
    this.checkpointId,
    this.planId,
  }) : rolledBack = rolledBack || rollbackStatus == ChangeRollbackStatus.success;

  /// 读取口径：优先结构化状态，旧记录回落到 [rolledBack] 镜像
  ChangeRollbackStatus get effectiveRollbackStatus =>
      rollbackStatus ??
      (rolledBack ? ChangeRollbackStatus.success : ChangeRollbackStatus.none);

  /// 是否已有回滚结果（成功 / 失败 / 跳过 / 未处理任一）
  bool get hasRollbackOutcome =>
      effectiveRollbackStatus != ChangeRollbackStatus.none;

  /// 旧记录没有来源信息（升级前写入的行，source 列不存在或为 null）
  bool get hasUnknownSource => source == null || source!.isEmpty;

  /// 旧的文件类记录：source 缺失且类型是 fileOperation。
  ///
  /// 这类记录的 `command` 可能是工具展示串（`file_write /x`），不能再按
  /// shell 语法推断解释或可逆性；UI 只显示影响说明与已落库的回滚事实。
  bool get isLegacyFileToolRecord =>
      hasUnknownSource && type == ChangeType.fileOperation;
}

/// 台账分页查询结果（SQL LIMIT/OFFSET，大表下不再全量载入内存）
class ChangeRecordPage {
  /// 当前页记录（按时间倒序）
  final List<ChangeRecord> records;

  /// 满足筛选条件的总条数（与当前页无关，供「已显示 X / 共 Y」使用）
  final int total;

  const ChangeRecordPage({required this.records, required this.total});
}

/// 主机维度聚合摘要（全主机总览视图）
///
/// 统计口径与 [ChangeRecordPage] 相同筛选条件下的记录；字段可为 0。
class HostChangeSummary {
  final String hostId;

  /// 该主机满足当前筛选条件的条数
  final int total;

  /// 最近一次变更时间（决定主机卡片排序）
  final DateTime lastTimestamp;

  /// 回滚失败条数（effectiveRollbackStatus == failed）
  final int rollbackFailed;

  /// 可撤销但尚未成功撤销的条数
  final int rollbackable;

  const HostChangeSummary({
    required this.hostId,
    required this.total,
    required this.lastTimestamp,
    this.rollbackFailed = 0,
    this.rollbackable = 0,
  });
}
