/// 多主机批量执行的单机结果（随 ToolResult/AgentEvent 持久化）
class HostExecutionResult {
  final String hostId;
  final bool success;
  final String? output;
  final String? error;
  final int? exitCode;
  final int? durationMs;
  final String? failureKind;

  /// 发布批次名（rollout 工具填充）
  final String? batch;

  /// 健康门结果：passed / failed / unsupported
  final String? healthStatus;
  final String? healthDetail;

  /// 回滚结果：success / failed / skipped
  final String? rollbackStatus;
  final String? rollbackDetail;

  const HostExecutionResult({
    required this.hostId,
    required this.success,
    this.output,
    this.error,
    this.exitCode,
    this.durationMs,
    this.failureKind,
    this.batch,
    this.healthStatus,
    this.healthDetail,
    this.rollbackStatus,
    this.rollbackDetail,
  });

  Map<String, dynamic> toJson() => {
        'hostId': hostId,
        'success': success,
        'output': output,
        'error': error,
        'exitCode': exitCode,
        'durationMs': durationMs,
        'failureKind': failureKind,
        'batch': batch,
        'healthStatus': healthStatus,
        'healthDetail': healthDetail,
        'rollbackStatus': rollbackStatus,
        'rollbackDetail': rollbackDetail,
      };

  factory HostExecutionResult.fromJson(Map<String, dynamic> json) {
    final hostId = json['hostId'];
    return HostExecutionResult(
      hostId: hostId is String ? hostId : '',
      success: json['success'] == true,
      output: json['output'] is String ? json['output'] as String : null,
      error: json['error'] is String ? json['error'] as String : null,
      exitCode: (json['exitCode'] as num?)?.toInt(),
      durationMs: (json['durationMs'] as num?)?.toInt(),
      failureKind:
          json['failureKind'] is String ? json['failureKind'] as String : null,
      batch: json['batch'] is String ? json['batch'] as String : null,
      healthStatus:
          json['healthStatus'] is String ? json['healthStatus'] as String : null,
      healthDetail:
          json['healthDetail'] is String ? json['healthDetail'] as String : null,
      rollbackStatus: json['rollbackStatus'] is String
          ? json['rollbackStatus'] as String
          : null,
      rollbackDetail: json['rollbackDetail'] is String
          ? json['rollbackDetail'] as String
          : null,
    );
  }
}
