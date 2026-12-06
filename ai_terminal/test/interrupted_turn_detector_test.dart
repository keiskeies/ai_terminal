import 'package:flutter_test/flutter_test.dart';

import 'package:ai_terminal/models/agent_event.dart';
import 'package:ai_terminal/models/operation_report.dart';
import 'package:ai_terminal/models/plan_step.dart';
import 'package:ai_terminal/utils/interrupted_turn_detector.dart';

void main() {
  group('isInterruptedTurn', () {
    test('new-format turn without finish/report is interrupted', () {
      final command = AgentEvent.command(
        'ls',
        id: 'c1',
        hostId: 'web-01',
        toolName: 'exec_command',
      );
      final result = AgentEvent.result(
        commandId: 'c1',
        success: true,
        durationMs: 12,
      );
      expect(isInterruptedTurn([command, result]), isTrue);
      expect(lastEventHostId([command, result]), 'web-01');
    });

    test('legacy events without new metadata are not mislabeled', () {
      final command = AgentEvent.command('ls', id: 'c1');
      final result = AgentEvent.result(commandId: 'c1', success: true);
      expect(isInterruptedTurn([command, result]), isFalse);
    });

    test('finish and report are terminal', () {
      final command = AgentEvent.command(
        'ls',
        id: 'c1',
        hostId: 'web-01',
        toolName: 'exec_command',
      );
      expect(
        isInterruptedTurn([command, AgentEvent.finish(summary: 'done')]),
        isFalse,
      );
      const report = OperationReport(
        operationId: 'op',
        goal: 'g',
        elapsedSeconds: 1,
        stepIndex: 1,
        commandSuccessCount: 1,
        commandFailureCount: 0,
        conclusion: 'done',
        finishState: 'success',
      );
      expect(
        isInterruptedTurn([command, AgentEvent.report(report)]),
        isFalse,
      );
    });

    test('plan without finish is interrupted', () {
      final plan = AgentEvent.plan([
        const PlanStep(title: '检查系统', status: PlanStepStatus.completed),
      ]);
      expect(isInterruptedTurn([plan]), isTrue);
    });

    test('empty events are not interrupted', () {
      expect(isInterruptedTurn(const []), isFalse);
    });
  });

  group('确认超时检测', _confirmTimeoutGroup);
}

/// E-3：超时中断要说清原因，否则用户会以为是点了取消或系统故障。
void _confirmTimeoutGroup() {
  test('超时 notice 能被识别出来', () {
    final timeout = AgentEvent.info('⏱ 确认超时（10 分钟无响应），已自动拒绝');
    expect(hasConfirmTimeoutNotice([timeout]), isTrue);
  });

  test('英文环境同样识别', () {
    final timeout = AgentEvent.info(
        '⏱ Confirmation timed out (no response for 10 minutes); auto-rejected');
    expect(hasConfirmTimeoutNotice([timeout]), isTrue);
  });

  test('noticeKind 命中即可，不依赖译文（其他语言下不能失效）', () {
    // 特征：文案已经完全本地化，既没有中文也没有英文关键词
    final e = AgentEvent.info('⏱ Délai de confirmation dépassé',
        noticeKind: 'confirm_timeout');
    expect(hasConfirmTimeoutNotice([e]), isTrue);
  });

  test('user_declined 不能被当成超时（归因不能反向污染）', () {
    final e = AgentEvent.info('❌ 用户拒绝', noticeKind: 'user_declined');
    expect(hasConfirmTimeoutNotice([e]), isFalse);
  });

  test('没有超时 notice 时返回 false（不能把普通中断说成超时）', () {
    final declined = AgentEvent.info('❌ 用户拒绝执行该操作');
    final command = AgentEvent.command('rm -rf /tmp/x');
    expect(hasConfirmTimeoutNotice([declined, command]), isFalse);
  });
}
