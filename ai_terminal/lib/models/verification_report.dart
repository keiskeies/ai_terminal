/// 验证检查类型
enum VerificationCheckType {
  service,
  port,
  http,
  config,
  log,
  process,
  disk,
  command,
}

/// 单项验证结果
///
/// 必须是三态：通过 / 失败 / 无法验证。
/// “无法验证”不能算通过，否则操作单会出现没有证据的绿灯。
enum VerificationItemStatus { passed, failed, unsupported }

class VerificationItemResult {
  final VerificationCheckType type;
  final String target;

  /// 期望值的人类可读描述
  final String expected;

  /// 实际观测值（截断）
  final String actual;
  final VerificationItemStatus status;

  /// 证据：实际执行的命令与输出摘要
  final String evidence;

  /// 在不支持时的具体原因
  final String? unsupportedReason;

  const VerificationItemResult({
    required this.type,
    required this.target,
    required this.expected,
    required this.actual,
    required this.status,
    this.evidence = '',
    this.unsupportedReason,
  });

  bool get passed => status == VerificationItemStatus.passed;
  bool get failed => status == VerificationItemStatus.failed;
  bool get unsupported => status == VerificationItemStatus.unsupported;

  Map<String, dynamic> toJson() => {
        'type': type.name,
        'target': target,
        'expected': expected,
        'actual': actual,
        'status': status.name,
        'evidence': evidence,
        'unsupportedReason': unsupportedReason,
      };

  factory VerificationItemResult.fromJson(Map<String, dynamic> json) {
    return VerificationItemResult(
      type: VerificationCheckType.values.asNameMap()[json['type']] ??
          VerificationCheckType.command,
      target: json['target'] as String? ?? '',
      expected: json['expected'] as String? ?? '',
      actual: json['actual'] as String? ?? '',
      status: VerificationItemStatus.values.asNameMap()[json['status']] ??
          VerificationItemStatus.unsupported,
      evidence: json['evidence'] as String? ?? '',
      unsupportedReason: json['unsupportedReason'] as String?,
    );
  }
}

/// 一次验证运行的完整报告
class VerificationReport {
  final String hostId;
  final String? taskId;
  final DateTime startedAt;
  final DateTime finishedAt;
  final List<VerificationItemResult> items;

  const VerificationReport({
    required this.hostId,
    this.taskId,
    required this.startedAt,
    required this.finishedAt,
    required this.items,
  });

  int get passedCount => items.where((e) => e.passed).length;
  int get failedCount => items.where((e) => e.failed).length;
  int get unsupportedCount => items.where((e) => e.unsupported).length;

  bool get isEmpty => items.isEmpty;

  /// 全部通过且没有“无法验证”项
  bool get allPassed =>
      items.isNotEmpty && failedCount == 0 && unsupportedCount == 0;

  /// 有失败或无法验证项（不能对外声称已验证）
  bool get hasUnresolved => failedCount > 0 || unsupportedCount > 0;

  Map<String, dynamic> toJson() => {
        'hostId': hostId,
        'taskId': taskId,
        'startedAt': startedAt.toIso8601String(),
        'finishedAt': finishedAt.toIso8601String(),
        'items': items.map((e) => e.toJson()).toList(growable: false),
      };

  factory VerificationReport.fromJson(Map<String, dynamic> json) {
    final raw = json['items'];
    return VerificationReport(
      hostId: json['hostId'] as String? ?? 'local',
      taskId: json['taskId'] as String?,
      startedAt: DateTime.tryParse(json['startedAt'] as String? ?? '') ??
          DateTime.now(),
      finishedAt: DateTime.tryParse(json['finishedAt'] as String? ?? '') ??
          DateTime.now(),
      items: raw is List
          ? raw
              .whereType<Map>()
              .map((e) => VerificationItemResult.fromJson(
                  Map<String, dynamic>.from(e)))
              .toList(growable: false)
          : const [],
    );
  }
}

/// 验证检查请求（由 verify 工具参数构造）
class VerificationCheck {
  final VerificationCheckType type;

  /// 服务名 / 端口 / URL / 配置路径 / 日志目标 / 进程名 / 磁盘路径 / 命令
  final String target;

  /// 期望值（optional）：active、200、90、1 等
  final String? expected;

  /// http 关键字
  final String? keyword;

  /// 进程最少数量
  final int? minCount;

  /// 磁盘使用率上限（百分比）
  final int? threshold;

  const VerificationCheck({
    required this.type,
    required this.target,
    this.expected,
    this.keyword,
    this.minCount,
    this.threshold,
  });
}
