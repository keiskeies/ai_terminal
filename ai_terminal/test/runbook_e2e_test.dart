import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:ai_terminal/core/builtin_runbooks.dart';
import 'package:ai_terminal/core/l10n_holder.dart';
import 'package:ai_terminal/l10n/app_localizations_zh.dart';
import 'package:ai_terminal/models/agent_event.dart';
import 'package:ai_terminal/models/agent_memory.dart';
import 'package:ai_terminal/models/agent_permission_mode.dart';
import 'package:ai_terminal/models/ai_model_config.dart';
import 'package:ai_terminal/models/host_config.dart';
import 'package:ai_terminal/models/plan_step.dart';
import 'package:ai_terminal/services/agent_engine.dart';
import 'package:ai_terminal/services/ai_service.dart';
import 'package:ai_terminal/services/ssh_service.dart';
import 'support/e2e_ssh.dart';

/// 真实 LLM + 真实 SSH 的运维模板（Runbook）端到端测试：
/// 直接使用内置模板内容驱动 Agent，验证执行清单在任务结束前随每一步刷新，
/// 而不是只在 finish 时一次性补勾。
///
/// 运行：
///   E2E_LLM_BASE_URL=... E2E_LLM_API_KEY=... E2E_LLM_MODEL=... \
///   E2E_SSH_HOST=... E2E_SSH_PORT=... E2E_SSH_USER=... E2E_SSH_PASSWORD=... \
///   flutter test --no-pub test/runbook_e2e_test.dart

final _env = Platform.environment;
final _llmBase = _env['E2E_LLM_BASE_URL'];
final _llmKey = _env['E2E_LLM_API_KEY'];
final _llmModel = _env['E2E_LLM_MODEL'];
final _sshHost = _env['E2E_SSH_HOST'];
final _sshUser = _env['E2E_SSH_USER'];
final _sshPassword = _env['E2E_SSH_PASSWORD'];
final _sshPort = int.tryParse(_env['E2E_SSH_PORT'] ?? '') ?? 22;
final _enabled = _llmBase?.isNotEmpty == true &&
    _llmKey?.isNotEmpty == true &&
    _llmModel?.isNotEmpty == true &&
    _sshHost?.isNotEmpty == true &&
    _sshUser?.isNotEmpty == true &&
    _sshPassword != null;
const _skipReason =
    'Set E2E_LLM_BASE_URL / E2E_LLM_API_KEY / E2E_LLM_MODEL and E2E_SSH_* to run';

void main() {
  setUpAll(() async {
    if (!L10n.isReady) L10n.setup(AppLocalizationsZh());
    await setUpE2EHostKeyTrust();
  });

  tearDownAll(tearDownE2EHostKeyTrust);

  group('Runbook real LLM E2E', skip: _enabled ? false : _skipReason, () {
    test('内置磁盘排查模板：执行清单在过程中逐步刷新', () async {
      final runbook = BuiltinRunbooks.all
          .firstWhere((r) => r.id == 'builtin_disk_check');
      final ssh = SSHService(HostConfig.create(
        id: 'runbook-e2e',
        name: 'Runbook E2E',
        host: _sshHost!,
        port: _sshPort,
        username: _sshUser!,
        authType: 'password',
      ));
      await connectE2ESsh(ssh,
          password: _sshPassword!,
          user: _sshUser!,
          host: _sshHost!,
          port: _sshPort);

      final events = <AgentEvent>[];
      final engine = AgentEngine(
        aiProvider: OpenAIProvider(),
        modelConfig: AIModelConfig.create(
          id: 'runbook-e2e',
          provider: 'openai',
          name: 'Runbook E2E',
          apiKey: _llmKey!,
          baseUrl: _llmBase!,
          modelName: _llmModel!,
          maxTokens: 4096,
          supportsFunctionCalling: false,
        ),
        memory: AgentMemory(),
        maxSteps: 40,
        hostId: 'runbook-e2e',
      )..setPermissionMode(AgentPermissionMode.auto);
      engine.onEvent = events.add;

      try {
        final running = engine.startTask(runbook.content, ssh);
        final done = Completer<bool>();
        final timer = Timer(const Duration(minutes: 12), () {
          if (!done.isCompleted) done.complete(false);
        });
        running.whenComplete(() {
          if (!done.isCompleted) done.complete(true);
          timer.cancel();
        });
        final finished = await done.future;
        timer.cancel();
        if (!finished) {
          engine.cancelTask();
          await running;
        }
      } finally {
        try {
          await ssh.disconnect();
        } catch (_) {}
      }

      final firstResultIdx = events.indexWhere((e) => e.isResult);
      final reportIdx = events.indexWhere((e) => e.isReport);
      expect(firstResultIdx, greaterThanOrEqualTo(0), reason: '模型没有执行任何命令');
      expect(reportIdx, greaterThan(firstResultIdx), reason: '任务没有产出报告');

      final report = events[reportIdx].operationReport!;
      // ignore: avoid_print
      print('RUNBOOK_REPORT state=${report.finishState} '
          'plan=${report.plan.map((s) => '${s.title}:${s.status.name}').join(' | ')}');

      expect(report.plan.length, greaterThanOrEqualTo(3),
          reason: '模板任务应生成多步执行清单');
      expect(
          report.plan.every((s) =>
              s.status != PlanStepStatus.pending &&
              s.status != PlanStepStatus.inProgress),
          isTrue,
          reason: 'finish 时清单不应残留待处理/进行中项: '
              '${report.plan.map((s) => '${s.title}:${s.status.name}').join(' | ')}');

      // 关键断言：首条命令执行后、finish 之前，必须出现过“部分完成 + 仍有未完成”
      // 的清单快照，证明清单是随步骤刷新的，而不是最后一次性补勾。
      final initialPlan =
          events.where((e) => e.isPlan).first.planSteps ?? const <PlanStep>[];
      String signature(List<PlanStep> steps) =>
          steps.map((s) => '${s.title}:${s.status.name}').join('|');
      final midTaskPlans = <List<PlanStep>>[];
      for (var i = firstResultIdx; i < reportIdx; i++) {
        final e = events[i];
        if (e.isPlan && e.planSteps != null) midTaskPlans.add(e.planSteps!);
      }
      final progressedMidTask = midTaskPlans.any((steps) =>
          signature(steps) != signature(initialPlan) &&
          steps.any((s) => s.status == PlanStepStatus.completed) &&
          steps.any((s) => s.status == PlanStepStatus.pending ||
              s.status == PlanStepStatus.inProgress));
      expect(progressedMidTask, isTrue,
          reason: '执行清单在任务结束前没有刷新（只在 finish 时补勾）');
    }, timeout: const Timeout(Duration(minutes: 14)));
  });
}
