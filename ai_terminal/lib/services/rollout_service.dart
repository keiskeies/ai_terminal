import 'dart:math';

import '../core/safety_guard.dart';
import '../models/rollout.dart';
import '../utils/audit_logger.dart';
import '../utils/rollback_advisor.dart';
import 'agent_logger.dart' show agentLogger;
import 'checkpoint_service.dart';
import 'command_executor.dart';
import 'daos.dart';
import 'host_profile_service.dart';
import 'multi_host_executor.dart';
import 'verification_service.dart';

/// 发布计划构建/执行失败（带可展示原因）
class RolloutException implements Exception {
  RolloutException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 多机发布编排（WP6）
///
/// 在 `exec_batch` 之上收敛出可控发布：
/// - 批次：canary → 剩余主机（可显式分号分批 / 按分组分批）
/// - 每批先执行命令，再跑健康门（复用 WP4 VerificationService）
/// - 失败即停（stopOnFailure），可选按主机回滚已执行批次的 WP2 checkpoint
/// - 只读命令按 maxParallel 并行；修改命令始终串行，保持安全语义
///
/// 不引入独立守护进程：所有状态在本次工具调用内存中完成，
/// 结果通过 ToolResult.hostResults 复用到现有编排矩阵。
class RolloutService {
  RolloutService({
    CheckpointService? checkpoints,
    VerificationService? verification,
    HostProfileService? profiles,
  })  : _checkpoints = checkpoints ?? CheckpointService(),
        _verification = verification ?? VerificationService(),
        _profiles = profiles ?? HostProfileService();

  final CheckpointService _checkpoints;
  final VerificationService _verification;
  final HostProfileService _profiles;

  /// 构建发布计划（含漂移检查与连接性提示）
  Future<RolloutPlan> buildPlan({
    required String command,
    required List<String> hostIds,
    String explicitBatches = '',
    String groupBy = '',
    int canaryCount = 1,
    int maxParallel = 1,
    bool stopOnFailure = true,
    bool rollbackOnFailure = false,
    RolloutHealthCheck? healthCheck,
    int timeoutSeconds = 120,
    bool driftCheck = false,
    Set<String>? connectedHostIds,
  }) async {
    final cmd = command.trim();
    if (cmd.isEmpty) throw RolloutException('缺少 command 参数');
    final uniqueHosts = <String>[];
    for (final raw in hostIds) {
      final h = raw.trim();
      if (h.isEmpty || uniqueHosts.contains(h)) continue;
      uniqueHosts.add(h);
    }
    if (uniqueHosts.isEmpty && explicitBatches.trim().isEmpty) {
      throw RolloutException('缺少 hostIds 参数（或用 batches 显式声明批次）');
    }

    final warnings = <String>[];
    final allowed = uniqueHosts.isEmpty
        ? _hostsFromExplicitBatches(explicitBatches)
        : uniqueHosts;
    if (allowed.isEmpty) throw RolloutException('没有可发布的主机');

    final batches = _buildBatches(
      allowed: allowed,
      explicitBatches: explicitBatches,
      groupBy: groupBy,
      canaryCount: canaryCount,
      maxParallel: maxParallel,
      warnings: warnings,
    );

    for (final hostId in allowed) {
      if (HostsDao.getCachedById(hostId) == null) {
        warnings.add('主机 $hostId 不在已保存的主机列表中（连接状态未知）');
      } else if (connectedHostIds != null && !connectedHostIds.contains(hostId)) {
        warnings.add('主机 $hostId 当前未连接，执行时会被标记为失败');
      }
    }

    // 漂移检查：当前画像 vs 上一版基线。只有存在两版画像且确有变化才警告；
    // 缺画像不阻塞（否则第一次发布永远做不了）。
    final driftHostIds = <String>[];
    if (driftCheck) {
      for (final hostId in allowed) {
        try {
          final diff = await _profiles.diff(hostId);
          if (diff == null) continue;
          if (diff.fromCollectedAt == null) continue;
          if (diff.isEmpty) continue;
          driftHostIds.add(hostId);
          final lines = diff.toLines();
          final preview = lines.take(3).join('；');
          warnings.add('主机 $hostId 自上次采集后发生 ${lines.length} 项漂移：'
              '${preview.length <= 240 ? preview : '${preview.substring(0, 240)}…'}');
        } catch (e) {
          agentLogger.debug('Rollout', '漂移检查失败(忽略): $hostId, $e');
        }
      }
    }

    final plan = RolloutPlan(
      id: 'rollout_${DateTime.now().millisecondsSinceEpoch}_'
          '${Random().nextInt(1 << 16).toRadixString(16)}',
      command: cmd,
      batches: batches,
      stopOnFailure: stopOnFailure,
      rollbackOnFailure: rollbackOnFailure,
      maxParallel: max(1, maxParallel),
      timeoutSeconds: timeoutSeconds.clamp(5, 600),
      createdAt: DateTime.now(),
      healthCheck: (healthCheck == null || healthCheck.isEmpty)
          ? null
          : healthCheck,
      warnings: warnings,
      driftHostIds: driftHostIds,
    );
    return plan;
  }

  /// 执行发布计划
  Future<RolloutResult> execute({
    required RolloutPlan plan,
    required MultiHostExecutor executor,
    String? taskId,
    void Function(String message)? onProgress,
  }) async {
    final runTaskId = taskId ?? plan.id;
    final readOnly = SafetyGuard.check(plan.command) == SafetyLevel.safe;
    final outcomes = <String, RolloutHostOutcome>{};
    for (final batch in plan.batches) {
      for (final hostId in batch.hostIds) {
        outcomes[hostId] = RolloutHostOutcome(
            hostId: hostId, batchName: batch.name);
      }
    }
    final executedHosts = <String>[];
    var aborted = false;
    String? abortReason;

    void skipRemaining(String reason) {
      for (final batch in plan.batches) {
        for (final hostId in batch.hostIds) {
          final o = outcomes[hostId]!;
          if (o.status == RolloutHostStatus.pending) {
            o.status = RolloutHostStatus.skipped;
            o.error = reason;
          }
        }
      }
    }

    Future<void> runOne(RolloutHostOutcome outcome) async {
      outcome.status = RolloutHostStatus.running;
      onProgress?.call('批次 ${outcome.batchName}: 执行 ${outcome.hostId}...');
      final hostExec = executor.executorFor(outcome.hostId);
      if (hostExec == null || !hostExec.isConnected) {
        outcome.status = RolloutHostStatus.failed;
        outcome.failureKind = 'disconnected';
        outcome.error = '主机未连接';
        return;
      }
      if (!readOnly) {
        await _capturePreState(
          taskId: runTaskId,
          hostId: outcome.hostId,
          executor: hostExec,
          command: plan.command,
        );
        executedHosts.add(outcome.hostId);
      }
      final result = await executor.executeOn(
        outcome.hostId,
        plan.command,
        timeout: Duration(seconds: plan.timeoutSeconds),
      );
      if (result == null) {
        outcome.status = RolloutHostStatus.failed;
        outcome.failureKind = 'disconnected';
        outcome.error = '主机未连接';
        return;
      }
      outcome.exitCode = result.exitCode;
      outcome.durationMs = result.duration.inMilliseconds;
      outcome.output = _truncate(result.stdout, 4000);
      if (result.success) {
        outcome.status = RolloutHostStatus.success;
      } else if (result.failureKind == CommandFailureKind.skipped ||
          result.failureKind == CommandFailureKind.cancelled) {
        outcome.status = RolloutHostStatus.skipped;
        outcome.failureKind = result.failureKind.name;
        outcome.error = MultiHostExecutor.failureDetail(result);
      } else {
        outcome.status = RolloutHostStatus.failed;
        outcome.failureKind = result.failureKind == CommandFailureKind.none
            ? 'failed'
            : result.failureKind.name;
        outcome.error = _truncate(MultiHostExecutor.failureDetail(result), 2000);
      }
      await _auditHost(outcome.hostId, plan.command, result);
    }

    outer:
    for (final batch in plan.batches) {
      if (aborted || executor.isCancelled) {
        if (!aborted) {
          aborted = true;
          abortReason = '任务已取消';
        }
        skipRemaining('前序批次中止，未执行');
        break;
      }
      onProgress?.call('开始批次 ${batch.name}（${batch.hostIds.length} 台）');
      if (readOnly) {
        // 只读命令按 maxParallel 分块并行
        final chunkSize = max(1, plan.maxParallel);
        for (var i = 0; i < batch.hostIds.length; i += chunkSize) {
          if (executor.isCancelled) {
            aborted = true;
            abortReason = '任务已取消';
            break;
          }
          final chunk = batch.hostIds
              .skip(i)
              .take(chunkSize)
              .map((id) => outcomes[id]!)
              .toList();
          await Future.wait(chunk.map(runOne));
        }
      } else {
        for (final hostId in batch.hostIds) {
          if (executor.isCancelled) {
            aborted = true;
            abortReason = '任务已取消';
            break;
          }
          await runOne(outcomes[hostId]!);
        }
      }

      if (!aborted && plan.healthCheck != null) {
        for (final hostId in batch.hostIds) {
          final outcome = outcomes[hostId]!;
          if (outcome.status != RolloutHostStatus.success) continue;
          await _runHealthGate(plan, outcome, executor, runTaskId, onProgress);
        }
      }

      final batchFailed = batch.hostIds.any((id) {
        final o = outcomes[id]!;
        if (o.status == RolloutHostStatus.failed ||
            o.status == RolloutHostStatus.skipped) {
          return true;
        }
        return plan.healthCheck != null &&
            (o.healthStatus == RolloutHealthStatus.failed ||
                o.healthStatus == RolloutHealthStatus.unsupported);
      });
      if (batchFailed && plan.stopOnFailure) {
        aborted = true;
        abortReason = '批次 ${batch.name} 未通过，已停止后续批次';
        skipRemaining('前序批次失败，未执行');
        break outer;
      }
    }

    // 失败回滚：只回滚真正派发过修改命令的主机，逆序执行
    if (aborted &&
        plan.rollbackOnFailure &&
        !readOnly &&
        executedHosts.isNotEmpty) {
      onProgress?.call('开始回滚 ${executedHosts.length} 台已执行主机...');
      for (final hostId in executedHosts.reversed) {
        final outcome = outcomes[hostId]!;
        final hostExec = executor.executorFor(hostId);
        if (hostExec == null || !hostExec.isConnected) {
          outcome.rollbackStatus = RolloutRollbackStatus.skipped;
          outcome.rollbackDetail = '主机未连接，无法回滚';
          continue;
        }
        try {
          final report = await _checkpoints.rollback(
            runTaskId,
            hostId: hostId,
            executor: hostExec,
            isLocal: hostId == 'local',
            onProgress: (msg) => onProgress?.call('[$hostId] $msg'),
          );
          if (report.isEmpty) {
            outcome.rollbackStatus = RolloutRollbackStatus.skipped;
            outcome.rollbackDetail = '没有可回滚的变更条目';
          } else if (report.fullyRestored) {
            outcome.rollbackStatus = RolloutRollbackStatus.success;
            outcome.rollbackDetail =
                '已恢复 ${report.successCount} 项变更（逆序）';
          } else {
            outcome.rollbackStatus = RolloutRollbackStatus.failed;
            outcome.rollbackDetail =
                '回滚未完全成功：成功 ${report.successCount} / 失败 ${report.failureCount}'
                '${report.skippedCount > 0 ? ' / 跳过 ${report.skippedCount}' : ''}';
          }
        } catch (e) {
          outcome.rollbackStatus = RolloutRollbackStatus.failed;
          outcome.rollbackDetail = '回滚异常: $e';
        }
      }
    }

    return RolloutResult(
      planId: plan.id,
      taskId: runTaskId,
      outcomes: plan.batches
          .expand((b) => b.hostIds)
          .map((id) => outcomes[id]!)
          .toList(growable: false),
      finishedAt: DateTime.now(),
      aborted: aborted,
      abortReason: abortReason,
    );
  }

  // ═══════════════════════════════════════════════════════
  // 批次构建
  // ═══════════════════════════════════════════════════════

  List<String> _hostsFromExplicitBatches(String raw) {
    final out = <String>[];
    for (final segment in raw.split(';')) {
      for (final h in segment.split(',')) {
        final t = h.trim();
        if (t.isNotEmpty && !out.contains(t)) out.add(t);
      }
    }
    return out;
  }

  List<RolloutBatch> _buildBatches({
    required List<String> allowed,
    required String explicitBatches,
    required String groupBy,
    required int canaryCount,
    required int maxParallel,
    required List<String> warnings,
  }) {
    if (explicitBatches.trim().isNotEmpty) {
      final batches = <RolloutBatch>[];
      final assigned = <String>{};
      var index = 0;
      for (final segment in explicitBatches.split(';')) {
        final ids = segment
            .split(',')
            .map((e) => e.trim())
            .where((e) => e.isNotEmpty && allowed.contains(e))
            .toList(growable: false);
        if (ids.isEmpty) continue;
        index++;
        for (final id in ids) {
          assigned.add(id);
        }
        batches.add(RolloutBatch(name: '批次$index', hostIds: ids));
      }
      final missing =
          allowed.where((h) => !assigned.contains(h)).toList(growable: false);
      if (missing.isNotEmpty) {
        warnings.add('${missing.join('、')} 未在 batches 中声明，已并入最后一批');
        if (batches.isEmpty) {
          batches.add(RolloutBatch(name: '批次1', hostIds: missing));
        } else {
          final last = batches.removeLast();
          batches.add(RolloutBatch(
              name: last.name, hostIds: [...last.hostIds, ...missing]));
        }
      }
      return batches;
    }

    if (groupBy.trim().toLowerCase() == 'group') {
      final groups = <String, List<String>>{};
      for (final hostId in allowed) {
        final group = HostsDao.getCachedById(hostId)?.group ?? '未分组';
        groups.putIfAbsent(group, () => []).add(hostId);
      }
      final names = groups.keys.toList()..sort();
      return names
          .map((name) => RolloutBatch(name: name, hostIds: groups[name]!))
          .toList(growable: false);
    }

    // 默认：canary（前 N 台）→ 其余按 maxParallel 分块
    if (allowed.length == 1) {
      return [RolloutBatch(name: 'canary', hostIds: allowed)];
    }
    final canarySize = canaryCount.clamp(1, allowed.length - 1);
    final canary = allowed.take(canarySize).toList(growable: false);
    final rest = allowed.skip(canarySize).toList(growable: false);
    final batches = <RolloutBatch>[
      RolloutBatch(name: 'canary', hostIds: canary),
    ];
    final chunk = max(1, maxParallel);
    var index = 0;
    for (var i = 0; i < rest.length; i += chunk) {
      index++;
      batches.add(RolloutBatch(
        name: '批次$index',
        hostIds: rest.skip(i).take(chunk).toList(growable: false),
      ));
    }
    return batches;
  }

  // ═══════════════════════════════════════════════════════
  // 健康门 / 快照 / 审计
  // ═══════════════════════════════════════════════════════

  Future<void> _runHealthGate(
    RolloutPlan plan,
    RolloutHostOutcome outcome,
    MultiHostExecutor executor,
    String taskId,
    void Function(String message)? onProgress,
  ) async {
    final hostExec = executor.executorFor(outcome.hostId);
    if (hostExec == null || !hostExec.isConnected) {
      outcome.healthStatus = RolloutHealthStatus.unsupported;
      outcome.healthDetail = '主机未连接，无法执行健康检查';
      return;
    }
    onProgress?.call('健康门: ${outcome.hostId} ${plan.healthCheck!.describe()}');
    try {
      final report = await _verification.run(
        checks: plan.healthCheck!.toChecks(),
        executor: hostExec,
        isLocal: outcome.hostId == 'local',
        hostId: outcome.hostId,
        taskId: taskId,
      );
      if (report.items.isEmpty) {
        outcome.healthStatus = RolloutHealthStatus.unsupported;
        outcome.healthDetail = '没有可执行的检查项';
        return;
      }
      final detail = report.items
          .map((i) => '${i.type.name}:${i.target}=${i.actual}'
              '${i.expected.isEmpty ? '' : '（期望 ${i.expected}）'}')
          .join('；');
      if (report.failedCount > 0) {
        outcome.healthStatus = RolloutHealthStatus.failed;
        outcome.healthDetail = detail;
      } else if (report.unsupportedCount > 0) {
        // 无法验证不算通过：宁可停下让人确认，也不虚报健康
        outcome.healthStatus = RolloutHealthStatus.unsupported;
        outcome.healthDetail = '$detail（含无法验证项）';
      } else {
        outcome.healthStatus = RolloutHealthStatus.passed;
        outcome.healthDetail = detail;
      }
    } catch (e) {
      outcome.healthStatus = RolloutHealthStatus.failed;
      outcome.healthDetail = '健康检查异常: $e';
    }
  }

  /// 修改命令执行前按 WP2 口径采集内容级快照
  Future<void> _capturePreState({
    required String taskId,
    required String hostId,
    required CommandExecutor executor,
    required String command,
  }) async {
    try {
      final target = RollbackAdvisor.analyze(command);
      if (target == null) {
        await _checkpoints.captureCommand(
          taskId: taskId,
          hostId: hostId,
          command: command,
          success: true,
          rollbackCommand: null,
        );
        return;
      }
      final isLocal = hostId == 'local';
      final useSudo = command.trimLeft().startsWith('sudo ');
      switch (target.type) {
        case ModifyTargetType.configFile:
        case ModifyTargetType.fileWrite:
          await _checkpoints.captureFile(
            taskId: taskId,
            hostId: hostId,
            path: target.name,
            executor: executor,
            isLocal: isLocal,
          );
          break;
        case ModifyTargetType.service:
          await _checkpoints.captureService(
            taskId: taskId,
            hostId: hostId,
            unit: target.name,
            executor: executor,
            isLocal: isLocal,
            useSudo: useSudo,
          );
          break;
        case ModifyTargetType.package:
          await _checkpoints.capturePackage(
            taskId: taskId,
            hostId: hostId,
            packageName: target.name,
            executor: executor,
            isLocal: isLocal,
          );
          break;
        case ModifyTargetType.permission:
          if (target.name.contains('/')) {
            await _checkpoints.captureFile(
              taskId: taskId,
              hostId: hostId,
              path: target.name,
              executor: executor,
              isLocal: isLocal,
              note: '权限变更：文件内容与 mode 已快照',
            );
          } else {
            await _checkpoints.captureCommand(
              taskId: taskId,
              hostId: hostId,
              command: command,
              success: true,
              rollbackCommand: null,
            );
          }
          break;
        case ModifyTargetType.unknown:
          await _checkpoints.captureCommand(
            taskId: taskId,
            hostId: hostId,
            command: command,
            success: true,
            rollbackCommand: null,
          );
          break;
      }
    } catch (e) {
      // 快照失败不能阻断发布，但必须留痕；回滚报告会如实说明缺口
      agentLogger.warn('Rollout', '发布前快照失败(忽略): $hostId, $e');
    }
  }

  Future<void> _auditHost(
      String hostId, String command, CommandResult result) async {
    try {
      await AuditLogger.log(
        hostId: hostId,
        command: command,
        safetyLevel: SafetyGuard.check(command).name,
        output: _truncate(
            result.success
                ? (result.stdout.isEmpty ? '(无输出)' : result.stdout)
                : MultiHostExecutor.failureDetail(result),
            4000),
        executed: true,
        metadata: {'source': 'rollout'},
      );
    } catch (e) {
      agentLogger.warn('Rollout', '发布审计失败(忽略): $e');
    }
  }

  static String _truncate(String text, int max) =>
      text.length <= max ? text : '${text.substring(0, max)}…';

  /// 供工具层生成计划摘要文本
  static String formatPlan(RolloutPlan plan) {
    final buf = StringBuffer();
    buf.writeln('# 发布计划 ${plan.id}');
    buf.writeln('命令: ${plan.command}');
    buf.writeln('批次: ${plan.batches.length} · 主机: ${plan.allHostIds.length} · '
        'maxParallel=${plan.maxParallel} · 超时=${plan.timeoutSeconds}s');
    buf.writeln('失败策略: ${plan.stopOnFailure ? '停止后续批次' : '继续其余批次'}'
        ' · 失败回滚: ${plan.rollbackOnFailure ? '是' : '否'}');
    buf.writeln('健康门: ${plan.healthCheck?.describe() ?? '未配置'}');
    for (final batch in plan.batches) {
      buf.writeln('- ${batch.name}: ${batch.hostIds.join(', ')}');
    }
    if (plan.warnings.isNotEmpty) {
      buf.writeln('\n⚠ 警告:');
      for (final w in plan.warnings) {
        buf.writeln('- $w');
      }
    }
    if (plan.hasDrift) {
      buf.writeln('\n⚠ 漂移主机: ${plan.driftHostIds.join(', ')}'
          '（执行时需显式 acceptDrift: true）');
    }
    return buf.toString().trimRight();
  }
}
