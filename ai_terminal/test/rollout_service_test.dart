import 'dart:async';
import 'dart:typed_data';

import 'package:ai_terminal/core/safety_guard.dart';
import 'package:ai_terminal/models/agent_permission_mode.dart';
import 'package:ai_terminal/models/host_profile.dart';
import 'package:ai_terminal/models/rollout.dart';
import 'package:ai_terminal/models/task_checkpoint.dart';
import 'package:ai_terminal/models/task_rollback_report.dart';
import 'package:ai_terminal/models/verification_report.dart';
import 'package:ai_terminal/services/agent_host_registry.dart';
import 'package:ai_terminal/services/checkpoint_service.dart';
import 'package:ai_terminal/services/command_executor.dart';
import 'package:ai_terminal/services/host_profile_service.dart';
import 'package:ai_terminal/services/multi_host_executor.dart';
import 'package:ai_terminal/services/rollout_service.dart';
import 'package:ai_terminal/services/verification_service.dart';
import 'package:flutter_test/flutter_test.dart';

class _HostFake implements CommandExecutor {
  _HostFake(this.hostId, {this.exitCode = 0, this.connected = true});

  final String hostId;
  int exitCode;
  bool connected;

  @override
  bool get isConnected => connected;

  @override
  Stream<String> get output => const Stream.empty();

  @override
  void execute(String command) {}

  @override
  void writeToTerminal(String data) {}

  @override
  Future<CommandResult> executeAndWait(
    String command, {
    Duration timeout = const Duration(seconds: 60),
    Completer<void>? cancelToken,
    String? sudoPassword,
    Future<String?> Function(String prompt)? onInteractivePrompt,
  }) async =>
      CommandResult(
        stdout: exitCode == 0 ? 'ok-$hostId' : '',
        stderr: exitCode == 0 ? '' : 'boom-$hostId',
        exitCode: exitCode,
        duration: const Duration(milliseconds: 5),
      );

  @override
  Future<CommandResult> writeFileViaPty({
    required String path,
    required Uint8List content,
    bool useSudo = false,
    Duration timeout = const Duration(seconds: 30),
    Completer<void>? cancelToken,
  }) async =>
      CommandResult(
          stdout: '', stderr: '', exitCode: 0, duration: Duration.zero);

  @override
  Future<String> runOnce(String command,
          {Duration timeout = const Duration(seconds: 5)}) async =>
      '';
}

class _FakeVerification extends VerificationService {
  _FakeVerification(this.failFor);

  final Set<String> failFor;
  int calls = 0;

  @override
  Future<VerificationReport> run({
    required List<VerificationCheck> checks,
    required CommandExecutor? executor,
    required bool isLocal,
    required String hostId,
    String? taskId,
  }) async {
    calls++;
    final failed = failFor.contains(hostId);
    return VerificationReport(
      hostId: hostId,
      taskId: taskId,
      startedAt: DateTime.now(),
      finishedAt: DateTime.now(),
      items: checks
          .map((c) => VerificationItemResult(
                type: c.type,
                target: c.target,
                expected: 'active',
                actual: failed ? 'inactive' : 'active',
                status: failed
                    ? VerificationItemStatus.failed
                    : VerificationItemStatus.passed,
              ))
          .toList(growable: false),
    );
  }
}

class _FakeProfiles extends HostProfileService {
  _FakeProfiles(this.driftingHosts);

  final Set<String> driftingHosts;

  @override
  Future<HostDiff?> diff(String hostId) async {
    if (!driftingHosts.contains(hostId)) return null;
    return HostDiff(
      fromCollectedAt: DateTime.now().subtract(const Duration(days: 1)),
      toCollectedAt: DateTime.now(),
      addedServices: const ['redis'],
      removedPorts: const [8080],
    );
  }
}

class _FakeCheckpoints extends CheckpointService {
  final List<String> rollbackHosts = [];
  bool restored = true;

  @override
  Future<CheckpointEntry?> captureFile({
    required String taskId,
    required String hostId,
    required String path,
    required CommandExecutor? executor,
    required bool isLocal,
    String? note,
  }) async =>
      null;

  @override
  Future<CheckpointEntry?> captureService({
    required String taskId,
    required String hostId,
    required String unit,
    required CommandExecutor? executor,
    required bool isLocal,
    bool useSudo = false,
    String? note,
  }) async =>
      null;

  @override
  Future<CheckpointEntry?> capturePackage({
    required String taskId,
    required String hostId,
    required String packageName,
    required CommandExecutor? executor,
    required bool isLocal,
  }) async =>
      null;

  @override
  Future<CheckpointEntry?> captureCommand({
    required String taskId,
    required String hostId,
    required String command,
    required bool success,
    int? exitCode,
    String? rollbackCommand,
  }) async =>
      null;

  @override
  Future<TaskRollbackReport> rollback(
    String taskId, {
    required CommandExecutor? executor,
    required bool isLocal,
    String? hostId,
    void Function(String message)? onProgress,
  }) async {
    rollbackHosts.add(hostId ?? '');
    final items = <RollbackItemResult>[
      RollbackItemResult(
        target: hostId ?? '',
        kind: CheckpointEntryKind.command,
        success: restored,
        skipped: !restored,
        message: restored ? '已恢复' : '未能恢复',
      ),
    ];
    return TaskRollbackReport(
      checkpointId: 'cp-$hostId',
      taskId: taskId,
      hostId: hostId ?? '',
      startedAt: DateTime.now(),
      finishedAt: DateTime.now(),
      items: items,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('发布计划批次', () {
    test('默认 canary + 剩余按 maxParallel 分块', () async {
      final plan = await RolloutService().buildPlan(
        command: 'echo deploy > /tmp/app.conf',
        hostIds: const ['h1', 'h2', 'h3', 'h4'],
        canaryCount: 1,
        maxParallel: 2,
      );
      expect(plan.batches.length, 3);
      expect(plan.batches[0].name, 'canary');
      expect(plan.batches[0].hostIds, ['h1']);
      expect(plan.batches[1].hostIds, ['h2', 'h3']);
      expect(plan.batches[2].hostIds, ['h4']);
      expect(plan.allHostIds.length, 4);
    });

    test('显式批次：未声明主机并入最后一批并告警', () async {
      final plan = await RolloutService().buildPlan(
        command: 'ls /tmp',
        hostIds: const ['h1', 'h2', 'h3'],
        explicitBatches: 'h1;h2',
      );
      expect(plan.batches.length, 2);
      expect(plan.batches[0].hostIds, ['h1']);
      expect(plan.batches[1].hostIds, ['h2', 'h3']);
      expect(plan.warnings.any((w) => w.contains('未在 batches')), isTrue);
    });

    test('canaryCount 超过主机数时至少保留一台非 canary', () async {
      final plan = await RolloutService().buildPlan(
        command: 'ls /tmp',
        hostIds: const ['h1', 'h2'],
        canaryCount: 5,
      );
      expect(plan.batches.length, 2);
      expect(plan.batches[0].name, 'canary');
      expect(plan.batches[0].hostIds, ['h1']);
      expect(plan.batches[1].hostIds, ['h2']);
    });

    test('漂移检查：有基线变化的机器进入 driftHostIds', () async {
      final service = RolloutService(
          profiles: _FakeProfiles({'h2'}));
      final plan = await service.buildPlan(
        command: 'echo deploy > /tmp/app.conf',
        hostIds: const ['h1', 'h2'],
        driftCheck: true,
      );
      expect(plan.hasDrift, isTrue);
      expect(plan.driftHostIds, ['h2']);
      expect(plan.warnings.any((w) => w.contains('漂移')), isTrue);
    });

    test('缺少主机时拒绝构建', () async {
      await expectLater(
        RolloutService().buildPlan(command: 'ls /tmp', hostIds: const []),
        throwsA(isA<RolloutException>()),
      );
    });

    test('计划 JSON 往返', () async {
      final plan = await RolloutService().buildPlan(
        command: 'systemctl restart nginx',
        hostIds: const ['h1', 'h2'],
        rollbackOnFailure: true,
        healthCheck: const RolloutHealthCheck(
          type: VerificationCheckType.service,
          targets: ['nginx'],
          expected: 'active',
        ),
      );
      final round = RolloutPlan.fromJson(plan.toJson());
      expect(round.command, plan.command);
      expect(round.batches.length, plan.batches.length);
      expect(round.rollbackOnFailure, isTrue);
      expect(round.healthCheck?.targets, ['nginx']);
    });
  });

  group('发布执行', () {
    late AgentHostRegistry registry;
    late MultiHostExecutor mh;

    setUp(() {
      registry = AgentHostRegistry();
      mh = MultiHostExecutor(registry,
          permissionModeProvider: () => AgentPermissionMode.fullAuto);
    });

    test('全部成功 + 健康门通过', () async {
      registry.setExecutor('h1', _HostFake('h1'));
      registry.setExecutor('h2', _HostFake('h2'));
      final service = RolloutService(
        verification: _FakeVerification({}),
        checkpoints: _FakeCheckpoints(),
        profiles: _FakeProfiles({}),
      );
      final plan = await service.buildPlan(
        command: 'echo deploy > /tmp/app.conf',
        hostIds: const ['h1', 'h2'],
        healthCheck: const RolloutHealthCheck(
          type: VerificationCheckType.service,
          targets: ['app'],
          expected: 'active',
        ),
      );
      final result = await service.execute(plan: plan, executor: mh);

      expect(result.allSuccess, isTrue);
      expect(result.successCount, 2);
      expect(result.aborted, isFalse);
      expect(
          result.outcomes.every(
              (o) => o.healthStatus == RolloutHealthStatus.passed),
          isTrue);
      expect(result.formatText(), contains('成功 2'));
    });

    test('任务取消：中止发布并把未执行主机标记 skipped', () async {
      registry.setExecutor('h1', _HostFake('h1'));
      registry.setExecutor('h2', _HostFake('h2'));
      mh.cancelToken = Completer<void>()..complete();
      final service = RolloutService(
        verification: _FakeVerification({}),
        checkpoints: _FakeCheckpoints(),
        profiles: _FakeProfiles({}),
      );
      final plan = await service.buildPlan(
        command: 'echo deploy > /tmp/app.conf',
        hostIds: const ['h1', 'h2'],
      );
      final result = await service.execute(plan: plan, executor: mh);

      expect(result.aborted, isTrue);
      expect(result.abortReason, contains('取消'));
      expect(
          result.outcomes
              .every((o) => o.status == RolloutHostStatus.skipped),
          isTrue);
      expect(result.successCount, 0);
    });

    test('canary 健康门失败：停止后续批次，未执行主机标记 skipped', () async {
      registry.setExecutor('h1', _HostFake('h1'));
      registry.setExecutor('h2', _HostFake('h2'));
      registry.setExecutor('h3', _HostFake('h3'));
      final service = RolloutService(
        verification: _FakeVerification({'h1'}),
        checkpoints: _FakeCheckpoints(),
        profiles: _FakeProfiles({}),
      );
      final plan = await service.buildPlan(
        command: 'echo deploy > /tmp/app.conf',
        hostIds: const ['h1', 'h2', 'h3'],
        canaryCount: 1,
        maxParallel: 1,
        healthCheck: const RolloutHealthCheck(
          type: VerificationCheckType.service,
          targets: ['app'],
        ),
      );
      final result = await service.execute(plan: plan, executor: mh);

      expect(result.aborted, isTrue);
      expect(result.abortReason, contains('canary'));
      final h1 = result.outcomes.firstWhere((o) => o.hostId == 'h1');
      expect(h1.status, RolloutHostStatus.success);
      expect(h1.healthStatus, RolloutHealthStatus.failed);
      final h2 = result.outcomes.firstWhere((o) => o.hostId == 'h2');
      expect(h2.status, RolloutHostStatus.skipped);
      expect(result.skippedCount, 2);
    });

    test('中止后按主机逆序回滚已执行批次', () async {
      registry.setExecutor('h1', _HostFake('h1'));
      registry.setExecutor('h2', _HostFake('h2'));
      final checkpoints = _FakeCheckpoints();
      final service = RolloutService(
        verification: _FakeVerification({'h1'}),
        checkpoints: checkpoints,
        profiles: _FakeProfiles({}),
      );
      final plan = await service.buildPlan(
        command: 'echo deploy > /tmp/app.conf',
        hostIds: const ['h1', 'h2'],
        canaryCount: 1,
        healthCheck: const RolloutHealthCheck(
          type: VerificationCheckType.service,
          targets: ['app'],
        ),
        rollbackOnFailure: true,
      );
      final result = await service.execute(plan: plan, executor: mh);

      expect(result.aborted, isTrue);
      expect(checkpoints.rollbackHosts, ['h1']);
      final h1 = result.outcomes.firstWhere((o) => o.hostId == 'h1');
      expect(h1.rollbackStatus, RolloutRollbackStatus.success);
      expect(result.rollbackCount, 1);
      expect(result.formatText(), contains('已回滚'));
    });

    test('命令失败：默认停止后续批次并保留失败输出', () async {
      registry.setExecutor('h1', _HostFake('h1', exitCode: 2));
      registry.setExecutor('h2', _HostFake('h2'));
      final service = RolloutService(
        verification: _FakeVerification({}),
        checkpoints: _FakeCheckpoints(),
        profiles: _FakeProfiles({}),
      );
      final plan = await service.buildPlan(
        command: 'echo deploy > /tmp/app.conf',
        hostIds: const ['h1', 'h2'],
        canaryCount: 1,
      );
      final result = await service.execute(plan: plan, executor: mh);

      expect(result.aborted, isTrue);
      final h1 = result.outcomes.firstWhere((o) => o.hostId == 'h1');
      expect(h1.status, RolloutHostStatus.failed);
      expect(h1.exitCode, 2);
      expect(h1.error, contains('boom-h1'));
      final h2 = result.outcomes.firstWhere((o) => o.hostId == 'h2');
      expect(h2.status, RolloutHostStatus.skipped);
    });

    test('主机未连接：该主机失败且不会被误判为成功', () async {
      registry.setExecutor('h1', _HostFake('h1'));
      registry.setExecutor('h2', _HostFake('h2', connected: false));
      final service = RolloutService(
        verification: _FakeVerification({}),
        checkpoints: _FakeCheckpoints(),
        profiles: _FakeProfiles({}),
      );
      final plan = await service.buildPlan(
        command: 'echo deploy > /tmp/app.conf',
        hostIds: const ['h1', 'h2'],
        canaryCount: 1,
      );
      final result = await service.execute(plan: plan, executor: mh);

      final h2 = result.outcomes.firstWhere((o) => o.hostId == 'h2');
      expect(h2.status, RolloutHostStatus.failed);
      expect(h2.failureKind, 'disconnected');
      expect(result.failureCount, 1);
    });

    test('只读命令并行执行且不采集快照', () async {
      registry.setExecutor('h1', _HostFake('h1'));
      registry.setExecutor('h2', _HostFake('h2'));
      final checkpoints = _FakeCheckpoints();
      final service = RolloutService(
        verification: _FakeVerification({}),
        checkpoints: checkpoints,
        profiles: _FakeProfiles({}),
      );
      expect(SafetyGuard.check('ls /tmp'), SafetyLevel.safe);
      final plan = await service.buildPlan(
        command: 'ls /tmp',
        hostIds: const ['h1', 'h2'],
        canaryCount: 1,
        maxParallel: 2,
      );
      final result = await service.execute(plan: plan, executor: mh);

      expect(result.allSuccess, isTrue);
      expect(checkpoints.rollbackHosts, isEmpty);
      final res = await mh.executeOn('h1', 'ls /tmp');
      expect(res?.success, isTrue);
    });
  });
}
