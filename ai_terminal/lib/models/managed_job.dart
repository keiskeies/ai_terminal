import 'dart:convert';

/// 托管后台作业状态
///
/// [starting] 在启动命令发出到拿到 pid 之间；
/// [lost] 表示进程已消失但没留下退出码文件（崩溃、被外部 kill、断开前未落盘）。
enum ManagedJobStatus { starting, running, exited, failed, cancelled, lost }

/// 托管后台作业 — 备份/构建/迁移/rsync 等长任务
///
/// 作业由 [ManagedJobService] 用平台原生方式脱离当前终端运行：
/// - POSIX: `setsid sh <script>`，脚本末尾把退出码写入 exit 文件；
/// - Windows: `Start-Process powershell -EncodedCommand`，wrapper 写退出码。
///
/// 作业不随 Agent 任务结束而终止：它们就是用来跑得比一次对话更久的。
class ManagedJob {
  const ManagedJob({
    required this.id,
    required this.hostId,
    this.taskId,
    required this.command,
    this.description = '',
    this.pid,
    this.logPath,
    this.exitPath,
    this.status = ManagedJobStatus.starting,
    this.exitCode,
    required this.startedAt,
    this.finishedAt,
    this.expiresAt,
    this.platform = 'posix',
  });

  final String id;
  final String hostId;
  final String? taskId;
  final String command;
  final String description;
  final int? pid;
  final String? logPath;
  final String? exitPath;
  final ManagedJobStatus status;
  final int? exitCode;
  final DateTime startedAt;
  final DateTime? finishedAt;
  final DateTime? expiresAt;

  /// posix | windows — 决定状态/日志/取消命令的包装方式
  final String platform;

  bool get isWindows => platform == 'windows';

  bool get isActive =>
      status == ManagedJobStatus.starting ||
      status == ManagedJobStatus.running;

  Duration? get duration {
    final end = finishedAt ?? DateTime.now();
    if (end.isBefore(startedAt)) return Duration.zero;
    return end.difference(startedAt);
  }

  String get statusLabel {
    switch (status) {
      case ManagedJobStatus.starting:
        return '启动中';
      case ManagedJobStatus.running:
        return '运行中';
      case ManagedJobStatus.exited:
        return '已完成';
      case ManagedJobStatus.failed:
        return '失败';
      case ManagedJobStatus.cancelled:
        return '已取消';
      case ManagedJobStatus.lost:
        return '丢失';
    }
  }

  ManagedJob copyWith({
    int? pid,
    String? logPath,
    String? exitPath,
    ManagedJobStatus? status,
    int? exitCode,
    DateTime? finishedAt,
    DateTime? expiresAt,
  }) {
    return ManagedJob(
      id: id,
      hostId: hostId,
      taskId: taskId,
      command: command,
      description: description,
      pid: pid ?? this.pid,
      logPath: logPath ?? this.logPath,
      exitPath: exitPath ?? this.exitPath,
      status: status ?? this.status,
      exitCode: exitCode ?? this.exitCode,
      startedAt: startedAt,
      finishedAt: finishedAt ?? this.finishedAt,
      expiresAt: expiresAt ?? this.expiresAt,
      platform: platform,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'hostId': hostId,
        if (taskId != null) 'taskId': taskId,
        'command': command,
        'description': description,
        if (pid != null) 'pid': pid,
        if (logPath != null) 'logPath': logPath,
        if (exitPath != null) 'exitPath': exitPath,
        'status': status.name,
        if (exitCode != null) 'exitCode': exitCode,
        'startedAt': startedAt.toIso8601String(),
        if (finishedAt != null) 'finishedAt': finishedAt!.toIso8601String(),
        if (expiresAt != null) 'expiresAt': expiresAt!.toIso8601String(),
        'platform': platform,
      };

  factory ManagedJob.fromJson(Map<String, dynamic> json) {
    return ManagedJob(
      id: json['id'] as String? ?? '',
      hostId: json['hostId'] as String? ?? 'local',
      taskId: json['taskId'] as String?,
      command: json['command'] as String? ?? '',
      description: json['description'] as String? ?? '',
      pid: (json['pid'] as num?)?.toInt(),
      logPath: json['logPath'] as String?,
      exitPath: json['exitPath'] as String?,
      status: _statusFromName(json['status'] as String?),
      exitCode: (json['exitCode'] as num?)?.toInt(),
      startedAt: _parseDate(json['startedAt']) ?? DateTime.now(),
      finishedAt: _parseDate(json['finishedAt']),
      expiresAt: _parseDate(json['expiresAt']),
      platform: json['platform'] as String? ?? 'posix',
    );
  }

  static ManagedJobStatus _statusFromName(String? name) {
    for (final s in ManagedJobStatus.values) {
      if (s.name == name) return s;
    }
    return ManagedJobStatus.lost;
  }

  static DateTime? _parseDate(Object? raw) {
    if (raw is String) return DateTime.tryParse(raw);
    if (raw is num) {
      return DateTime.fromMillisecondsSinceEpoch(raw.toInt());
    }
    return null;
  }

  /// 供模型/界面展示的一行摘要
  String toSummaryLine() {
    final code = exitCode == null ? '' : ' exit=$exitCode';
    final dur = duration;
    final durText = dur == null
        ? ''
        : ' ${dur.inMinutes > 0 ? '${dur.inMinutes}m' : '${dur.inSeconds}s'}';
    final desc = description.trim().isEmpty ? command : description;
    final oneLine = desc.replaceAll(RegExp(r'\s+'), ' ');
    final short = oneLine.length <= 120 ? oneLine : '${oneLine.substring(0, 120)}…';
    return '[$id] ${statusLabel}$code$durText | $short';
  }

  String toJsonString() => jsonEncode(toJson());
}
