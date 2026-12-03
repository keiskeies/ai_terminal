/// 变更目标类型
enum ChangePlanTargetType { file, service, package, permission, command }

/// 变更风险等级（与 SafetyGuard 语义对齐）
enum ChangePlanRisk { info, warn, destructive, blocked }

/// 变更计划状态
enum ChangePlanStatus {
  pending,
  approved,
  rejected,
  executed,
  failed,

  /// dry-run 预检失败，执行被阻止
  dryRunBlocked,
  expired,
}

/// 单个文件的统一 diff
class FileChangeDiff {
  final String path;
  final String unified;
  final int additions;
  final int deletions;
  final bool truncated;

  /// 变更前文件不存在（新建）
  final bool created;

  const FileChangeDiff({
    required this.path,
    required this.unified,
    this.additions = 0,
    this.deletions = 0,
    this.truncated = false,
    this.created = false,
  });

  Map<String, dynamic> toJson() => {
        'path': path,
        'unified': unified,
        'additions': additions,
        'deletions': deletions,
        'truncated': truncated,
        'created': created,
      };

  factory FileChangeDiff.fromJson(Map<String, dynamic> json) => FileChangeDiff(
        path: json['path'] as String? ?? '',
        unified: json['unified'] as String? ?? '',
        additions: (json['additions'] as num?)?.toInt() ?? 0,
        deletions: (json['deletions'] as num?)?.toInt() ?? 0,
        truncated: json['truncated'] == true,
        created: json['created'] == true,
      );
}

/// dry-run 结果
///
/// 三态必须分开：通过 / 失败 / 不可用。
/// 把“不可用”显示成“通过”会让用户以为配置已经验证过。
class ChangeDryRun {
  final bool available;
  final bool? success;
  final String command;
  final String output;

  /// 不可用原因（例如目标没有对应校验器）
  final String? unavailableReason;

  const ChangeDryRun({
    required this.available,
    required this.success,
    required this.command,
    this.output = '',
    this.unavailableReason,
  });

  factory ChangeDryRun.unavailable(String reason) => ChangeDryRun(
        available: false,
        success: null,
        command: '',
        unavailableReason: reason,
      );

  Map<String, dynamic> toJson() => {
        'available': available,
        'success': success,
        'command': command,
        'output': output,
        'unavailableReason': unavailableReason,
      };

  factory ChangeDryRun.fromJson(Map<String, dynamic> json) => ChangeDryRun(
        available: json['available'] == true,
        success: json['success'] as bool?,
        command: json['command'] as String? ?? '',
        output: json['output'] as String? ?? '',
        unavailableReason: json['unavailableReason'] as String?,
      );
}

/// 变更计划：执行前可审的“改什么 / 影响谁 / 怎么退 / 怎么验”
class ChangePlan {
  final String id;
  final String taskId;
  final String hostId;
  final ChangePlanTargetType targetType;
  final String target;
  final String? command;
  final String? toolName;
  final ChangePlanRisk riskLevel;
  final List<String> affectedFiles;
  final List<String> affectedServices;
  final List<String> affectedHosts;
  final List<FileChangeDiff> diffs;
  final String rollbackPlan;
  final List<String> verifyPlan;
  final ChangeDryRun? dryRun;
  final ChangePlanStatus status;
  final DateTime createdAt;

  /// 影响面是否经过主机画像验证（无画像时降级为路径/服务名推断）
  final bool impactVerified;

  const ChangePlan({
    required this.id,
    required this.taskId,
    required this.hostId,
    required this.targetType,
    required this.target,
    this.command,
    this.toolName,
    required this.riskLevel,
    this.affectedFiles = const [],
    this.affectedServices = const [],
    this.affectedHosts = const [],
    this.diffs = const [],
    required this.rollbackPlan,
    this.verifyPlan = const [],
    this.dryRun,
    this.status = ChangePlanStatus.pending,
    required this.createdAt,
    this.impactVerified = false,
  });

  bool get hasDiff => diffs.any((d) => d.unified.trim().isNotEmpty);

  bool get dryRunBlocked =>
      dryRun != null && dryRun!.available && dryRun!.success == false;

  int get totalAdditions =>
      diffs.fold(0, (sum, d) => sum + d.additions);
  int get totalDeletions =>
      diffs.fold(0, (sum, d) => sum + d.deletions);

  ChangePlan copyWith({ChangePlanStatus? status}) => ChangePlan(
        id: id,
        taskId: taskId,
        hostId: hostId,
        targetType: targetType,
        target: target,
        command: command,
        toolName: toolName,
        riskLevel: riskLevel,
        affectedFiles: affectedFiles,
        affectedServices: affectedServices,
        affectedHosts: affectedHosts,
        diffs: diffs,
        rollbackPlan: rollbackPlan,
        verifyPlan: verifyPlan,
        dryRun: dryRun,
        status: status ?? this.status,
        createdAt: createdAt,
        impactVerified: impactVerified,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'taskId': taskId,
        'hostId': hostId,
        'targetType': targetType.name,
        'target': target,
        'command': command,
        'toolName': toolName,
        'riskLevel': riskLevel.name,
        'affectedFiles': affectedFiles,
        'affectedServices': affectedServices,
        'affectedHosts': affectedHosts,
        'diffs': diffs.map((d) => d.toJson()).toList(growable: false),
        'rollbackPlan': rollbackPlan,
        'verifyPlan': verifyPlan,
        'dryRun': dryRun?.toJson(),
        'status': status.name,
        'createdAt': createdAt.toIso8601String(),
        'impactVerified': impactVerified,
      };

  factory ChangePlan.fromJson(Map<String, dynamic> json) {
    final rawDiffs = json['diffs'];
    final rawDryRun = json['dryRun'];
    return ChangePlan(
      id: json['id'] as String? ?? '',
      taskId: json['taskId'] as String? ?? '',
      hostId: json['hostId'] as String? ?? 'local',
      targetType: ChangePlanTargetType.values.asNameMap()[json['targetType']] ??
          ChangePlanTargetType.command,
      target: json['target'] as String? ?? '',
      command: json['command'] as String?,
      toolName: json['toolName'] as String?,
      riskLevel: ChangePlanRisk.values.asNameMap()[json['riskLevel']] ??
          ChangePlanRisk.warn,
      affectedFiles: _strings(json['affectedFiles']),
      affectedServices: _strings(json['affectedServices']),
      affectedHosts: _strings(json['affectedHosts']),
      diffs: rawDiffs is List
          ? rawDiffs
              .whereType<Map>()
              .map((e) =>
                  FileChangeDiff.fromJson(Map<String, dynamic>.from(e)))
              .toList(growable: false)
          : const [],
      rollbackPlan: json['rollbackPlan'] as String? ?? '',
      verifyPlan: _strings(json['verifyPlan']),
      dryRun: rawDryRun is Map
          ? ChangeDryRun.fromJson(Map<String, dynamic>.from(rawDryRun))
          : null,
      status: ChangePlanStatus.values.asNameMap()[json['status']] ??
          ChangePlanStatus.pending,
      createdAt: DateTime.tryParse(json['createdAt'] as String? ?? '') ??
          DateTime.now(),
      impactVerified: json['impactVerified'] == true,
    );
  }

  static List<String> _strings(Object? raw) {
    if (raw is! List) return const [];
    return raw.whereType<String>().toList(growable: false);
  }
}
