import 'dart:convert';

import '../models/agent_permission_mode.dart';
import 'runbook.dart';
/// 定时 Runbook 调度（WP7）
///
/// 触发方式二选一：
/// - [intervalSeconds]：每隔 N 秒；
/// - [cron]：标准 5 段 cron（分 时 日 月 周，支持 * / 列表 / 区间 / 步长）。
///
/// 执行策略：
/// - 读类命令自动执行；写类命令在 permissionMode != fullAuto 时只记录“等待审批”；
/// - 错过执行（如 app 未运行）按 [catchUp] 决定补跑一次还是跳过并留痕；
/// - 每次执行写 runbook_runs，可按 [notify] 推送 webhook。
class RunbookSchedule {
  RunbookSchedule({
    required this.id,
    required this.runbookId,
    List<String>? hostIds,
    this.cron,
    this.intervalSeconds,
    this.permissionMode = AgentPermissionMode.ask,
    this.enabled = true,
    this.notify = true,
    this.catchUp = true,
    Map<String, String>? variables,
    this.lastRunAt,
    this.nextRunAt,
    required this.createdAt,
  })  : hostIds = hostIds ?? <String>[],
        variables = variables ?? <String, String>{};

  String id;
  String runbookId;
  List<String> hostIds;
  String? cron;
  int? intervalSeconds;
  AgentPermissionMode permissionMode;
  bool enabled;
  bool notify;
  bool catchUp;

  /// Runbook 里 {{var}} 的取值
  Map<String, String> variables;
  DateTime? lastRunAt;
  DateTime? nextRunAt;
  DateTime createdAt;

  bool get usesCron => cron != null && cron!.trim().isNotEmpty;

  String get frequencyLabel {
    if (usesCron) return 'cron: ${cron!.trim()}';
    final seconds = intervalSeconds ?? 0;
    if (seconds <= 0) return '未配置频率';
    if (seconds % 3600 == 0) return '每 ${seconds ~/ 3600} 小时';
    if (seconds % 60 == 0) return '每 ${seconds ~/ 60} 分钟';
    return '每 $seconds 秒';
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'runbookId': runbookId,
        'hostIds': hostIds,
        'cron': cron,
        'intervalSeconds': intervalSeconds,
        'permissionMode': permissionMode.name,
        'enabled': enabled,
        'notify': notify,
        'catchUp': catchUp,
        'variables': variables,
        'lastRunAt': lastRunAt?.toIso8601String(),
        'nextRunAt': nextRunAt?.toIso8601String(),
        'createdAt': createdAt.toIso8601String(),
      };

  factory RunbookSchedule.fromJson(Map<String, dynamic> json) {
    return RunbookSchedule(
      id: json['id'] as String? ?? '',
      runbookId: json['runbookId'] as String? ?? '',
      hostIds: (json['hostIds'] as List?)
              ?.map((e) => e.toString())
              .toList(growable: true) ??
          <String>[],
      cron: json['cron'] as String?,
      intervalSeconds: (json['intervalSeconds'] as num?)?.toInt(),
      permissionMode: AgentPermissionMode.values
              .asNameMap()[json['permissionMode']] ??
          AgentPermissionMode.ask,
      enabled: json['enabled'] != false,
      notify: json['notify'] != false,
      catchUp: json['catchUp'] != false,
      variables: (json['variables'] is Map)
          ? Map<String, String>.from((json['variables'] as Map)
              .map((k, v) => MapEntry(k.toString(), v.toString())))
          : <String, String>{},
      lastRunAt: _parseDate(json['lastRunAt']),
      nextRunAt: _parseDate(json['nextRunAt']),
      createdAt: _parseDate(json['createdAt']) ?? DateTime.now(),
    );
  }

  static DateTime? _parseDate(Object? raw) {
    if (raw is String) return DateTime.tryParse(raw);
    if (raw is num) return DateTime.fromMillisecondsSinceEpoch(raw.toInt());
    return null;
  }
}

/// 单次定时执行状态
enum RunbookRunStatus {
  running,
  success,
  failed,
  pendingApproval,
  skipped,

  /// Agent 任务已启动（结果由 Agent 任务自身通知）
  started,
}

class RunbookRunRecord {
  RunbookRunRecord({
    required this.id,
    required this.scheduleId,
    required this.runbookId,
    required this.startedAt,
    this.finishedAt,
    this.success = false,
    this.status = RunbookRunStatus.running,
    this.resultSummary,
    this.error,
    this.notified = false,
  });

  String id;
  String scheduleId;
  String runbookId;
  DateTime startedAt;
  DateTime? finishedAt;
  bool success;
  RunbookRunStatus status;
  String? resultSummary;
  String? error;

  /// 本次结果是否已成功推送通知（未配置/发送失败为 false）。
  bool notified;

  String get statusLabel {
    switch (status) {
      case RunbookRunStatus.running:
        return '执行中';
      case RunbookRunStatus.success:
        return '成功';
      case RunbookRunStatus.failed:
        return '失败';
      case RunbookRunStatus.pendingApproval:
        return '等待审批';
      case RunbookRunStatus.skipped:
        return '跳过';
      case RunbookRunStatus.started:
        return '已启动 Agent';
    }
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'scheduleId': scheduleId,
        'runbookId': runbookId,
        'startedAt': startedAt.toIso8601String(),
        'finishedAt': finishedAt?.toIso8601String(),
        'success': success,
        'status': status.name,
        'resultSummary': resultSummary,
        'error': error,
        'notified': notified,
      };

  factory RunbookRunRecord.fromJson(Map<String, dynamic> json) {
    return RunbookRunRecord(
      id: json['id'] as String? ?? '',
      scheduleId: json['scheduleId'] as String? ?? '',
      runbookId: json['runbookId'] as String? ?? '',
      startedAt:
          DateTime.tryParse(json['startedAt'] as String? ?? '') ?? DateTime.now(),
      finishedAt: json['finishedAt'] == null
          ? null
          : DateTime.tryParse(json['finishedAt'] as String),
      success: json['success'] == true,
      status: RunbookRunStatus.values.asNameMap()[json['status']] ??
          RunbookRunStatus.failed,
      resultSummary: json['resultSummary'] as String?,
      error: json['error'] as String?,
      notified: json['notified'] == true,
    );
  }
}

/// 调度器期望的 Runbook 查询（便于测试注入）
typedef RunbookLookup = Runbook? Function(String runbookId);

/// 单次执行结果（内部）
class ScheduledRunOutcome {
  const ScheduledRunOutcome({
    required this.status,
    this.success = false,
    this.summary,
    this.error,
  });

  final RunbookRunStatus status;
  final bool success;
  final String? summary;
  final String? error;
}

/// 定时命令执行结果（解析退出码后）
class ScheduledCommandResult {
  const ScheduledCommandResult({
    required this.success,
    required this.output,
    this.exitCode,
  });

  final bool success;
  final String output;
  final int? exitCode;
}

/// hostIds/变量在 DB 里用 JSON 文本存
String encodeStringList(List<String> values) => jsonEncode(values);

List<String> decodeStringList(String? raw) {
  if (raw == null || raw.trim().isEmpty) return <String>[];
  try {
    final decoded = jsonDecode(raw);
    if (decoded is List) {
      return decoded.map((e) => e.toString()).toList(growable: true);
    }
  } catch (_) {}
  return <String>[];
}

String encodeVariables(Map<String, String> variables) => jsonEncode(variables);

Map<String, String> decodeVariables(String? raw) {
  if (raw == null || raw.trim().isEmpty) return <String, String>{};
  try {
    final decoded = jsonDecode(raw);
    if (decoded is Map) {
      return decoded.map((k, v) => MapEntry(k.toString(), v.toString()));
    }
  } catch (_) {}
  return <String, String>{};
}
