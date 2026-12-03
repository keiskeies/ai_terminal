import 'verification_report.dart';

/// 发布批次：一批主机在同一阶段执行
class RolloutBatch {
  const RolloutBatch({required this.name, required this.hostIds});

  final String name;
  final List<String> hostIds;

  Map<String, dynamic> toJson() => {'name': name, 'hostIds': hostIds};

  factory RolloutBatch.fromJson(Map<String, dynamic> json) => RolloutBatch(
        name: json['name'] as String? ?? '',
        hostIds: (json['hostIds'] as List?)
                ?.map((e) => e.toString())
                .toList(growable: false) ??
            const [],
      );
}

/// 发布健康门（复用 WP4 的结构化检查）
class RolloutHealthCheck {
  const RolloutHealthCheck({
    required this.type,
    required this.targets,
    this.expected,
    this.keyword,
    this.minCount = 1,
    this.threshold = 90,
  });

  final VerificationCheckType type;
  final List<String> targets;
  final String? expected;
  final String? keyword;
  final int minCount;
  final int threshold;

  bool get isEmpty => targets.isEmpty;

  List<VerificationCheck> toChecks() => targets
      .map((t) => VerificationCheck(
            type: type,
            target: t,
            expected: expected,
            keyword: keyword,
            minCount: minCount,
            threshold: threshold,
          ))
      .toList(growable: false);

  String describe() {
    final exp = expected == null ? '' : ' expected=$expected';
    return '${type.name}:${targets.join(',')}$exp';
  }

  Map<String, dynamic> toJson() => {
        'type': type.name,
        'targets': targets,
        if (expected != null) 'expected': expected,
        if (keyword != null) 'keyword': keyword,
        'minCount': minCount,
        'threshold': threshold,
      };

  factory RolloutHealthCheck.fromJson(Map<String, dynamic> json) {
    final typeName = json['type'] as String? ?? 'service';
    final type = VerificationCheckType.values
        .firstWhere((t) => t.name == typeName,
            orElse: () => VerificationCheckType.service);
    return RolloutHealthCheck(
      type: type,
      targets: (json['targets'] as List?)
              ?.map((e) => e.toString())
              .toList(growable: false) ??
          const [],
      expected: json['expected'] as String?,
      keyword: json['keyword'] as String?,
      minCount: (json['minCount'] as num?)?.toInt() ?? 1,
      threshold: (json['threshold'] as num?)?.toInt() ?? 90,
    );
  }
}

/// 发布计划：批次 + 健康门 + 失败策略
class RolloutPlan {
  const RolloutPlan({
    required this.id,
    required this.command,
    required this.batches,
    required this.stopOnFailure,
    required this.rollbackOnFailure,
    required this.maxParallel,
    required this.timeoutSeconds,
    required this.createdAt,
    this.healthCheck,
    this.warnings = const [],
    this.driftHostIds = const [],
  });

  final String id;
  final String command;
  final List<RolloutBatch> batches;
  final bool stopOnFailure;
  final bool rollbackOnFailure;
  final int maxParallel;
  final int timeoutSeconds;
  final DateTime createdAt;
  final RolloutHealthCheck? healthCheck;

  /// 构建阶段发现的问题（未连接、缺画像漂移、显式批次未覆盖等）
  final List<String> warnings;

  /// 发现配置漂移的主机（执行时必须显式 acceptDrift）
  final List<String> driftHostIds;

  List<String> get allHostIds =>
      batches.expand((b) => b.hostIds).toList(growable: false);

  bool get hasDrift => driftHostIds.isNotEmpty;

  Map<String, dynamic> toJson() => {
        'id': id,
        'command': command,
        'batches': batches.map((b) => b.toJson()).toList(),
        'stopOnFailure': stopOnFailure,
        'rollbackOnFailure': rollbackOnFailure,
        'maxParallel': maxParallel,
        'timeoutSeconds': timeoutSeconds,
        'createdAt': createdAt.toIso8601String(),
        if (healthCheck != null) 'healthCheck': healthCheck!.toJson(),
        'warnings': warnings,
        'driftHostIds': driftHostIds,
      };

  factory RolloutPlan.fromJson(Map<String, dynamic> json) {
    return RolloutPlan(
      id: json['id'] as String? ?? '',
      command: json['command'] as String? ?? '',
      batches: (json['batches'] as List?)
              ?.whereType<Map>()
              .map((e) => RolloutBatch.fromJson(Map<String, dynamic>.from(e)))
              .toList(growable: false) ??
          const [],
      stopOnFailure: json['stopOnFailure'] != false,
      rollbackOnFailure: json['rollbackOnFailure'] == true,
      maxParallel: (json['maxParallel'] as num?)?.toInt() ?? 1,
      timeoutSeconds: (json['timeoutSeconds'] as num?)?.toInt() ?? 120,
      createdAt:
          DateTime.tryParse(json['createdAt'] as String? ?? '') ?? DateTime.now(),
      healthCheck: json['healthCheck'] is Map
          ? RolloutHealthCheck.fromJson(
              Map<String, dynamic>.from(json['healthCheck'] as Map))
          : null,
      warnings: (json['warnings'] as List?)
              ?.map((e) => e.toString())
              .toList(growable: false) ??
          const [],
      driftHostIds: (json['driftHostIds'] as List?)
              ?.map((e) => e.toString())
              .toList(growable: false) ??
          const [],
    );
  }
}

/// 单机发布状态
enum RolloutHostStatus { pending, running, success, failed, skipped }

/// 健康门结果
enum RolloutHealthStatus { notRun, passed, failed, unsupported }

/// 单机回滚结果
enum RolloutRollbackStatus { none, success, failed, skipped }

/// 单机发布结果
class RolloutHostOutcome {
  RolloutHostOutcome({
    required this.hostId,
    this.batchName = '',
    this.status = RolloutHostStatus.pending,
    this.output,
    this.error,
    this.exitCode,
    this.durationMs,
    this.failureKind,
    this.healthStatus = RolloutHealthStatus.notRun,
    this.healthDetail,
    this.rollbackStatus = RolloutRollbackStatus.none,
    this.rollbackDetail,
  });

  final String hostId;
  final String batchName;
  RolloutHostStatus status;
  String? output;
  String? error;
  int? exitCode;
  int? durationMs;
  String? failureKind;
  RolloutHealthStatus healthStatus;
  String? healthDetail;
  RolloutRollbackStatus rollbackStatus;
  String? rollbackDetail;

  bool get success => status == RolloutHostStatus.success;

  String get statusLabel {
    switch (status) {
      case RolloutHostStatus.pending:
        return '待执行';
      case RolloutHostStatus.running:
        return '执行中';
      case RolloutHostStatus.success:
        return '成功';
      case RolloutHostStatus.failed:
        return '失败';
      case RolloutHostStatus.skipped:
        return '未执行';
    }
  }

  String get healthLabel {
    switch (healthStatus) {
      case RolloutHealthStatus.notRun:
        return '';
      case RolloutHealthStatus.passed:
        return '健康检查通过';
      case RolloutHealthStatus.failed:
        return '健康检查失败';
      case RolloutHealthStatus.unsupported:
        return '健康检查无法验证';
    }
  }

  String get rollbackLabel {
    switch (rollbackStatus) {
      case RolloutRollbackStatus.none:
        return '';
      case RolloutRollbackStatus.success:
        return '已回滚';
      case RolloutRollbackStatus.failed:
        return '回滚失败';
      case RolloutRollbackStatus.skipped:
        return '回滚跳过';
    }
  }
}

/// 发布结果
class RolloutResult {
  RolloutResult({
    required this.planId,
    required this.taskId,
    required this.outcomes,
    required this.finishedAt,
    this.aborted = false,
    this.abortReason,
  });

  final String planId;
  final String taskId;
  final List<RolloutHostOutcome> outcomes;
  final DateTime finishedAt;
  final bool aborted;
  final String? abortReason;

  int get successCount =>
      outcomes.where((o) => o.status == RolloutHostStatus.success).length;
  int get failureCount =>
      outcomes.where((o) => o.status == RolloutHostStatus.failed).length;
  int get skippedCount =>
      outcomes.where((o) => o.status == RolloutHostStatus.skipped).length;
  int get rollbackCount => outcomes
      .where((o) => o.rollbackStatus == RolloutRollbackStatus.success)
      .length;

  bool get allSuccess =>
      outcomes.isNotEmpty &&
      outcomes.every((o) => o.status == RolloutHostStatus.success);

  String formatText() {
    final buf = StringBuffer();
    buf.writeln('# 发布结果 (${planId})');
    buf.writeln('成功 ${successCount} · 失败 ${failureCount} · 未执行 $skippedCount'
        '${rollbackCount > 0 ? ' · 已回滚 $rollbackCount' : ''}');
    if (aborted) {
      buf.writeln('已中止: ${abortReason ?? '未知原因'}');
    }
    for (final o in outcomes) {
      final parts = <String>[
        '[${o.hostId}]',
        o.statusLabel,
        if (o.batchName.isNotEmpty) '批次=${o.batchName}',
        if (o.exitCode != null) 'exit=${o.exitCode}',
        if (o.healthLabel.isNotEmpty) o.healthLabel,
        if (o.rollbackLabel.isNotEmpty) o.rollbackLabel,
      ];
      buf.writeln(parts.join(' | '));
      final detail = o.status == RolloutHostStatus.success
          ? (o.output ?? '')
          : (o.error ?? o.output ?? '');
      final oneLine = detail.replaceAll(RegExp(r'\s+'), ' ').trim();
      if (oneLine.isNotEmpty) {
        buf.writeln('  ${oneLine.length <= 240 ? oneLine : '${oneLine.substring(0, 240)}…'}');
      }
      if (o.healthDetail != null && o.healthDetail!.isNotEmpty) {
        final h = o.healthDetail!.replaceAll(RegExp(r'\s+'), ' ');
        buf.writeln('  健康门: ${h.length <= 240 ? h : '${h.substring(0, 240)}…'}');
      }
      if (o.rollbackDetail != null && o.rollbackDetail!.isNotEmpty) {
        final r = o.rollbackDetail!.replaceAll(RegExp(r'\s+'), ' ');
        buf.writeln('  回滚: ${r.length <= 240 ? r : '${r.substring(0, 240)}…'}');
      }
    }
    return buf.toString().trimRight();
  }
}
