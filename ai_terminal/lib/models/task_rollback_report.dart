import 'task_checkpoint.dart';

/// 任务级回滚中的单项结果
///
/// 三种终态必须分开：成功、失败、跳过（无法自动回滚/需要人工）。
/// 把“跳过”算作成功会让用户在系统其实没恢复时看到绿色。
class RollbackItemResult {
  final String target;
  final CheckpointEntryKind kind;
  final bool success;
  final bool skipped;
  final String message;

  /// 执行恢复命令时的输出摘要（截断，用于证据）
  final String? evidence;

  const RollbackItemResult({
    required this.target,
    required this.kind,
    required this.success,
    this.skipped = false,
    required this.message,
    this.evidence,
  });

  Map<String, dynamic> toJson() => {
        'target': target,
        'kind': kind.name,
        'success': success,
        'skipped': skipped,
        'message': message,
        'evidence': evidence,
      };

  factory RollbackItemResult.fromJson(Map<String, dynamic> json) {
    return RollbackItemResult(
      target: json['target'] as String? ?? '',
      kind: CheckpointEntryKind.values.asNameMap()[json['kind']] ??
          CheckpointEntryKind.command,
      success: json['success'] == true,
      skipped: json['skipped'] == true,
      message: json['message'] as String? ?? '',
      evidence: json['evidence'] as String?,
    );
  }
}

/// 任务级回滚报告
class TaskRollbackReport {
  final String checkpointId;
  final String taskId;
  final String hostId;
  final DateTime startedAt;
  final DateTime finishedAt;
  final List<RollbackItemResult> items;

  const TaskRollbackReport({
    required this.checkpointId,
    required this.taskId,
    required this.hostId,
    required this.startedAt,
    required this.finishedAt,
    required this.items,
  });

  int get successCount => items.where((e) => e.success && !e.skipped).length;
  int get failureCount => items.where((e) => !e.success && !e.skipped).length;
  int get skippedCount => items.where((e) => e.skipped).length;

  bool get isEmpty => items.isEmpty;

  /// 全部成功且没有跳过项，才能声称“已完全恢复”
  bool get fullyRestored =>
      items.isNotEmpty && failureCount == 0 && skippedCount == 0;

  bool get hasFailure => failureCount > 0 || skippedCount > 0;

  Map<String, dynamic> toJson() => {
        'checkpointId': checkpointId,
        'taskId': taskId,
        'hostId': hostId,
        'startedAt': startedAt.toIso8601String(),
        'finishedAt': finishedAt.toIso8601String(),
        'items': items.map((e) => e.toJson()).toList(growable: false),
      };
}
