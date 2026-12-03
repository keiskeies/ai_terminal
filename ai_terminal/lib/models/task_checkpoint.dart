import 'dart:convert';

/// 任务级 checkpoint 状态
///
/// - open：任务仍在执行，允许继续 capture
/// - committed：任务已正常结束，快照保留待用户回滚
/// - rolledBack：已整体回滚成功
/// - partial：回滚执行过但有失败项（不能对外声称已恢复）
enum CheckpointStatus { open, committed, rolledBack, partial }

/// checkpoint 条目类型
enum CheckpointEntryKind { file, service, package, command }

/// 一次任务产生的可回滚快照（任务级分组）
///
/// 与 ChangeRecord 的区别：台账记录“发生了什么”，checkpoint 记录“怎么退回去”。
/// 二者通过 taskId / checkpointId 关联，互不替代。
class TaskCheckpoint {
  final String id;
  final String taskId;
  final String hostId;
  final CheckpointStatus status;

  /// 已备份内容的总字节数（用于容量上限与展示）
  final int sizeBytes;
  final DateTime createdAt;
  final DateTime? finalizedAt;
  final DateTime? expiresAt;

  const TaskCheckpoint({
    required this.id,
    required this.taskId,
    required this.hostId,
    required this.status,
    this.sizeBytes = 0,
    required this.createdAt,
    this.finalizedAt,
    this.expiresAt,
  });

  bool get isOpen => status == CheckpointStatus.open;

  TaskCheckpoint copyWith({
    CheckpointStatus? status,
    int? sizeBytes,
    DateTime? finalizedAt,
    DateTime? expiresAt,
  }) {
    return TaskCheckpoint(
      id: id,
      taskId: taskId,
      hostId: hostId,
      status: status ?? this.status,
      sizeBytes: sizeBytes ?? this.sizeBytes,
      createdAt: createdAt,
      finalizedAt: finalizedAt ?? this.finalizedAt,
      expiresAt: expiresAt ?? this.expiresAt,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'taskId': taskId,
        'hostId': hostId,
        'status': status.name,
        'sizeBytes': sizeBytes,
        'createdAt': createdAt.toIso8601String(),
        'finalizedAt': finalizedAt?.toIso8601String(),
        'expiresAt': expiresAt?.toIso8601String(),
      };

  factory TaskCheckpoint.fromJson(Map<String, dynamic> json) {
    return TaskCheckpoint(
      id: json['id'] as String,
      taskId: json['taskId'] as String? ?? '',
      hostId: json['hostId'] as String? ?? 'local',
      status: CheckpointStatus.values.asNameMap()[json['status']] ??
          CheckpointStatus.open,
      sizeBytes: (json['sizeBytes'] as num?)?.toInt() ?? 0,
      createdAt: _date(json['createdAt']) ?? DateTime.now(),
      finalizedAt: _date(json['finalizedAt']),
      expiresAt: _date(json['expiresAt']),
    );
  }

  static DateTime? _date(Object? v) {
    if (v is String && v.trim().isNotEmpty) return DateTime.tryParse(v);
    if (v is int) return DateTime.fromMillisecondsSinceEpoch(v);
    return null;
  }
}

/// checkpoint 中的单条可回滚项
///
/// [before] 是采集时的结构化证据：
/// - file: `{exists, size, mode, owner, sha256}`
/// - service: `{active, enabled}`
/// - package: `{version}`
/// - command: `{safetyLevel, exitCode}`
class CheckpointEntry {
  final String id;
  final String checkpointId;
  final CheckpointEntryKind kind;

  /// 目标：文件路径 / 服务名 / 包名 / 变更命令摘要
  final String target;

  /// 远端/本机的备份文件路径；为 null 表示未备份（超限/不可读/新建）
  final String? backupPath;

  /// 修改前状态（结构化证据）
  final Map<String, dynamic> before;

  /// 可直接执行的恢复命令；null 表示需人工处理
  final String? rollbackCommand;

  /// 在同一 checkpoint 内的采集顺序（回滚时逆序执行）
  final int sequence;
  final DateTime createdAt;

  /// 归档所需体积（文件为原文件大小）
  final int sizeBytes;

  const CheckpointEntry({
    required this.id,
    required this.checkpointId,
    required this.kind,
    required this.target,
    this.backupPath,
    this.before = const {},
    this.rollbackCommand,
    required this.sequence,
    required this.createdAt,
    this.sizeBytes = 0,
  });

  bool get isRestorable =>
      (backupPath != null && backupPath!.isNotEmpty) ||
      rollbackCommand != null;

  Map<String, dynamic> toJson() => {
        'id': id,
        'checkpointId': checkpointId,
        'kind': kind.name,
        'target': target,
        'backupPath': backupPath,
        'before': before,
        'rollbackCommand': rollbackCommand,
        'sequence': sequence,
        'createdAt': createdAt.toIso8601String(),
        'sizeBytes': sizeBytes,
      };

  factory CheckpointEntry.fromJson(Map<String, dynamic> json) {
    return CheckpointEntry(
      id: json['id'] as String,
      checkpointId: json['checkpointId'] as String? ?? '',
      kind: CheckpointEntryKind.values.asNameMap()[json['kind']] ??
          CheckpointEntryKind.command,
      target: json['target'] as String? ?? '',
      backupPath: json['backupPath'] as String?,
      before: _map(json['before']),
      rollbackCommand: json['rollbackCommand'] as String?,
      sequence: (json['sequence'] as num?)?.toInt() ?? 0,
      createdAt: TaskCheckpoint._date(json['createdAt']) ?? DateTime.now(),
      sizeBytes: (json['sizeBytes'] as num?)?.toInt() ?? 0,
    );
  }

  static Map<String, dynamic> _map(Object? v) {
    if (v is Map) return Map<String, dynamic>.from(v);
    if (v is String && v.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(v);
        if (decoded is Map) return Map<String, dynamic>.from(decoded);
      } catch (_) {
        // 旧数据/损坏的 JSON 不应让整个快照不可用
      }
    }
    return const {};
  }
}
