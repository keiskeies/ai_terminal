import 'package:ai_terminal/models/agent_event.dart';
import 'package:ai_terminal/models/agent_goal.dart';
import 'package:ai_terminal/models/conversation.dart';
import 'package:ai_terminal/models/operation_report.dart';
import 'package:ai_terminal/models/plan_step.dart';
import 'package:ai_terminal/services/compaction_facts.dart';
import 'package:ai_terminal/services/history_policy.dart';
import 'package:ai_terminal/utils/goal_continuation.dart';
import 'package:flutter_test/flutter_test.dart';

/// 压缩保留分级的判定测试。
///
/// 分级落在代码而不是提示词里，所以这里验的是确定性：同样的输入必须得到同样的
/// 只读区，模型不合规也改不掉。
AgentEvent _result({
  String? commandId,
  bool success = true,
  String? command,
  int? exitCode,
  String? error,
  String? failureKind,
  String? outputTail,
  int? additions,
  int? deletions,
}) =>
    AgentEvent.result(
      commandId: commandId ?? 'c1',
      success: success,
      command: command,
      exitCode: exitCode,
      error: error,
      failureKind: failureKind,
      outputTail: outputTail,
      diffAdditions: additions,
      diffDeletions: deletions,
    );

OperationReport _report({
  String finishState = 'success',
  List<OperationChange> changes = const [],
  int failed = 0,
  List<String> nextActions = const [],
}) =>
    OperationReport(
      operationId: 'op1',
      goal: '把 nginx 换上',
      elapsedSeconds: 12,
      stepIndex: 3,
      commandSuccessCount: 2,
      commandFailureCount: failed,
      conclusion: '已切换到 nginx 1.24',
      finishState: finishState,
      changes: changes,
      nextActions: nextActions,
    );

void main() {
  group('CompactionFacts.extract 分级', () {
    test('短用户消息整条进只读区，观测与状态噪声不进', () {
      final facts = CompactionFacts.extract([
        ConvMessage.create(role: 'user', content: '只用 nginx，不要重启机器'),
        ConvMessage.create(role: 'user', content: '观测: 命令执行成功\n输出:\nhello'),
        ConvMessage.create(role: 'user', content: '任务已取消'),
      ]);
      expect(facts.userQuotes, ['只用 nginx，不要重启机器']);
      // 观测/噪声既不进只读区，也不占模型输入：只剩真实用户消息一条
      expect(facts.modelInput, hasLength(1));
      expect(facts.modelInput.single.content, '只用 nginx，不要重启机器');
    });

    test('长用户消息不进只读区，但按首尾精简后进模型', () {
      final long = '头' * 100 + '中' * 2000 + '尾' * 100;
      final facts = CompactionFacts.extract([
        ConvMessage.create(role: 'user', content: long),
      ]);
      expect(facts.userQuotes, isEmpty);
      final sent = facts.modelInput.single.content;
      expect(sent, contains('头' * 100));
      expect(sent, contains('尾' * 100));
      expect(sent, isNot(contains('中' * 500)));
      expect(sent, contains('已精简中段'));
    });

    test('失败命令抽取退出码/失败类型/错误首行', () {
      final facts = CompactionFacts.extract([
        ConvMessage.create(role: 'assistant', content: '执行失败', events: [
          _result(
            success: false,
            command: 'systemctl restart nginx',
            exitCode: 1,
            failureKind: 'non_zero_exit',
            error: 'Job for nginx.service failed\n第二行不该出现',
          ),
        ]),
      ]);
      expect(facts.failures.single, contains('systemctl restart nginx'));
      expect(facts.failures.single, contains('退出码 1'));
      expect(facts.failures.single, contains('non_zero_exit'));
      expect(facts.failures.single, contains('Job for nginx.service failed'));
      expect(facts.failures.single, isNot(contains('第二行')));
    });

    test('失败结果无 command 时回查同消息的 command 事件', () {
      final cmdEvent = AgentEvent.command('rm -rf /tmp/x', id: 'cmd-9');
      final facts = CompactionFacts.extract([
        ConvMessage.create(role: 'assistant', content: '清理', events: [
          cmdEvent,
          _result(commandId: 'cmd-9', success: false, exitCode: 2),
        ]),
      ]);
      expect(facts.failures.single, contains('rm -rf /tmp/x'));
    });

    test('被拦截命令进只读区并标注处置', () {
      final facts = CompactionFacts.extract([
        ConvMessage.create(role: 'assistant', content: '已拦截', events: [
          AgentEvent.command('mkfs.ext4 /dev/sda',
              blocked: true, riskLevel: 'blocked', permissionDecision: 'reject'),
        ]),
      ]);
      expect(facts.failures.single, contains('mkfs.ext4 /dev/sda'));
      expect(facts.failures.single, contains('策略拒绝'));
      expect(facts.failures.single, contains('风险 blocked'));
    });

    test('文件变更按 diff 进变更区，操作单带回滚命令', () {
      final facts = CompactionFacts.extract([
        ConvMessage.create(role: 'assistant', content: '改配置', events: [
          _result(command: '写 /etc/nginx/nginx.conf', additions: 12, deletions: 3),
        ]),
        ConvMessage.create(role: 'assistant', content: '操作单', events: [
          AgentEvent.report(_report(changes: [
            const OperationChange(
              id: 'ch1',
              command: 'sed -i 改 nginx.conf',
              type: 'file',
              rollbackCommand: 'cp /backup/nginx.conf /etc/nginx/',
              additions: 12,
              deletions: 3,
              success: true,
            ),
          ])),
        ]),
      ]);
      expect(facts.changes.first, contains('+12/-3'));
      expect(facts.changes.last, contains('回滚: cp /backup/nginx.conf'));
    });

    test('询问记录问过什么与用户选了什么', () {
      final facts = CompactionFacts.extract([
        ConvMessage.create(role: 'assistant', content: '问一下', events: [
          AgentEvent.ask('用 apt 还是源码安装？', ['apt', '源码'], id: 'a1')
            ..chosenAnswer = 'apt',
          AgentEvent.ask('未回答的问题', ['x'], id: 'a2'),
        ]),
      ]);
      expect(facts.decisions.single, contains('用 apt 还是源码安装'));
      expect(facts.decisions.single, contains('apt'));
      expect(facts.decisions.length, 1, reason: '未回答的提问不进只读区');
    });

    test('计划只保留最后一次声明里未完成的步骤', () {
      final facts = CompactionFacts.extract([
        ConvMessage.create(role: 'assistant', content: '早期计划', events: [
          AgentEvent.plan(const [
            PlanStep(title: '早期未做项', status: PlanStepStatus.pending),
          ]),
        ]),
        ConvMessage.create(role: 'assistant', content: '最新计划', events: [
          AgentEvent.plan(const [
            PlanStep(title: '已完成项', status: PlanStepStatus.completed),
            PlanStep(title: '装 nginx', status: PlanStepStatus.failed, note: '端口占用'),
            PlanStep(title: '配证书', status: PlanStepStatus.pending),
          ]),
        ]),
      ]);
      expect(facts.planUnfinished, hasLength(2));
      expect(facts.planUnfinished.join(), isNot(contains('早期未做项')));
      expect(facts.planUnfinished.join(), isNot(contains('已完成项')));
      expect(facts.planUnfinished.join(), contains('失败: 装 nginx（端口占用）'));
      expect(facts.planUnfinished.join(), contains('未完成: 配证书'));
    });

    test('终态与操作单结论进终态区，失败任务不会被写成成功', () {
      final facts = CompactionFacts.extract([
        ConvMessage.create(role: 'assistant', content: '结束', events: [
          AgentEvent.report(_report(
              finishState: 'failed',
              failed: 2,
              nextActions: ['检查端口占用后重试'])),
          AgentEvent.finish(summary: 'nginx 未启动', finishState: AgentFinishState.failed),
        ]),
      ]);
      final joined = facts.outcomes.join('\n');
      expect(joined, contains('任务[失败]'));
      expect(joined, contains('命令 2 成/2 败'));
      expect(joined, contains('建议: 检查端口占用后重试'));
      expect(joined, contains('结束: nginx 未启动'));
    });

    test('补充指令剥掉「用户补充:」前缀再进只读区', () {
      // 运行中补充由 provider 加前缀落库，前缀不是用户说的话
      final facts = CompactionFacts.extract([
        ConvMessage.create(role: 'user', content: '用户补充: 不要用 yum'),
      ]);
      expect(facts.userQuotes, ['不要用 yum']);
      // 模型输入保持落库原样，与注入引擎的内容一致
      expect(facts.modelInput.single.content, '用户补充: 不要用 yum');
    });

    test('每类只读区有条数上限，且留的是最新几条', () {
      final facts = CompactionFacts.extract([
        for (var i = 0; i < 40; i++)
          ConvMessage.create(role: 'user', content: '约束 $i'),
      ]);
      expect(facts.userQuotes, hasLength(8), reason: '原话类上限 8 条');
      // 越新的约束越接近当前动作：留最旧的 8 条等于丢掉用户最后说的话
      expect(facts.userQuotes.first, '约束 32');
      expect(facts.userQuotes.last, '约束 39');
      expect(facts.renderPinned().length, lessThan(2400));
    });

    test('只读区每行自带分类标签，合并后不会错挂标题', () {
      final facts = CompactionFacts.extract([
        ConvMessage.create(role: 'user', content: '不要重启机器'),
        ConvMessage.create(role: 'assistant', content: '失败', events: [
          _result(success: false, command: 'apt install nginx', exitCode: 100),
        ]),
      ]);
      final rendered = facts.renderPinned();
      expect(rendered, contains('- [原话] 不要重启机器'));
      expect(rendered, contains('- [失败] 命令: apt install nginx'));
      expect(rendered.split('\n').first, CompactionFacts.pinnedHeader);
    });

    test('空会话抽不出任何可保留内容', () {
      final facts = CompactionFacts.extract([]);
      expect(facts.hasPinned, isFalse);
      expect(facts.modelInput, isEmpty);
    });
  });

  group('目标模式续跑不进原话池', () {
    // 续跑提示词每轮都以 user 落库。整条进池时模板文字会占满原话名额，
    // 用户中途补的约束再也挤不进来——这是探针实测出的缺陷，不是假设。
    List<ConvMessage> _goalRounds({required int constraintAtRound}) {
      final now = DateTime(2026, 12, 1);
      final msgs = <ConvMessage>[];
      for (var i = 0; i < 10; i++) {
        if (i == constraintAtRound) {
          msgs.add(ConvMessage.create(
              role: 'user', content: '只用 apt，不要重启机器'));
        }
        msgs.add(ConvMessage.create(
          role: 'user',
          content: buildGoalContinuationPrompt(AgentGoal(
            id: 'g1',
            hostId: 'h1',
            objective: '把 nginx 换上并验证 80 端口',
            roundsUsed: i,
            createdAt: now,
            updatedAt: now,
          )),
        ));
      }
      return msgs;
    }

    test('续跑模板文字不进只读区，只留目标本身', () {
      final facts = CompactionFacts.extract(_goalRounds(constraintAtRound: 9));
      final rendered = facts.renderPinned();
      expect(rendered, contains('- [原话] 把 nginx 换上并验证 80 端口'));
      expect(rendered, isNot(contains(kGoalContinuationPrefix)));
      expect(rendered, isNot(contains('不要提前结束')));
      expect(rendered, isNot(contains(kGoalDoneMarker)));
      // 10 轮同一目标，去重后只占一个名额
      expect(facts.userQuotes, hasLength(2));
      // 模型输入仍保持落库原样，注入引擎的内容不变
      expect(facts.modelInput, hasLength(11));
    });

    test('第 9 轮补的约束仍进只读区（旧实现会永久丢失）', () {
      for (final round in [0, 3, 9]) {
        final facts = CompactionFacts.extract(_goalRounds(constraintAtRound: round));
        expect(facts.renderPinned(), contains('只用 apt，不要重启机器'),
            reason: '第 $round 轮的约束必须留住，越新越接近当前动作');
      }
    });

    test('中途改目标时两个目标都保留，顺序即时间序', () {
      final now = DateTime(2026, 12, 1);
      ConvMessage round(int used, String objective) => ConvMessage.create(
            role: 'user',
            content: buildGoalContinuationPrompt(AgentGoal(
              id: 'g1',
              hostId: 'h1',
              objective: objective,
              roundsUsed: used,
              createdAt: now,
              updatedAt: now,
            )),
          );
      final facts = CompactionFacts.extract([
        round(0, '装 nginx'),
        round(1, '装 nginx'),
        round(2, '改用 caddy，不要再动 nginx'),
      ]);
      expect(facts.userQuotes, ['装 nginx', '改用 caddy，不要再动 nginx']);
    });

    test('续跑提示词没有目标行时整条不进池', () {
      final facts = CompactionFacts.extract([
        ConvMessage.create(role: 'user', content: '$kGoalContinuationPrefix第 2/5 轮'),
      ]);
      expect(facts.userQuotes, isEmpty);
      expect(facts.modelInput, hasLength(1), reason: '仍要进模型输入');
    });
  });

  group('摘要分区合并', () {
    test('旧格式【关键事实】摘要被认成只读区，不会整段丢', () {
      final s = splitSummary('【关键事实】\n- 主机名 web1\n【对话进展】\n- 已装 nginx');
      expect(s.pinned, contains('主机名 web1'));
      expect(s.progress, contains('已装 nginx'));
      expect(splitSummary('【关键事实】\n- x').pinned, contains('x'));
    });

    test('标题同行带内容时内容不随标题丢失', () {
      final s = splitSummary('【对话进展】已装 nginx\n- 证书待配');
      expect(s.progress, '已装 nginx\n- 证书待配');
    });

    test('未知段落标记按进展处理，不固化成事实', () {
      final s = splitSummary('【模型自由发挥】\n- 也许有用');
      expect(s.pinned, isEmpty);
      expect(s.progress, contains('也许有用'));
    });

    test('模型提议的新事实与只读区按行去重合并', () {
      final merged = mergePinned(
        '- [原话] 不要重启机器\n- [失败] 命令: apt install nginx | 退出码 100',
        '[原话] 不要重启机器\n[事实] Ubuntu 22.04',
        2400,
      );
      expect(merged.split('\n').where((l) => l.contains('不要重启机器')), hasLength(1));
      expect(merged, contains('Ubuntu 22.04'));
    });

    test('合并只吃预算：溢出的行按剩余空间裁剪而不是整行丢弃', () {
      final merged = mergePinned('- 已有事实', '${'新' * 500}\n- 后来的事实', 40);
      expect(merged, startsWith('已有事实'));
      expect(merged.length, lessThanOrEqualTo(40));
      expect(merged.length, greaterThan(20), reason: '预算内必须有内容，否则等于压缩失败');
    });

    test('剩余预算小于阈值就收手，不塞碎片', () {
      final merged = mergePinned('', '${'长' * 100}\n后来的事实应该收手', 110);
      expect(merged.split('\n'), hasLength(1));
      expect(merged, isNot(contains('后来的事实应该收手')));
    });

    test('老区占满时本轮新增仍能落位', () {
      // 旧实现：既有条目先占位且无份额下限 → 老区满则新增一行都进不来，
      // 而调用方照样把消息标记 rolledUp，等于静默丢信息。
      final existing = List.generate(
              20, (i) => '- [原话] 既有事实编号 $i 内容若干').join('\n');
      final merged = mergePinned(existing, '- [原话] 第 9 轮补的约束：不要重启', 2400);
      expect(merged, contains('第 9 轮补的约束：不要重启'));
      expect(merged.length, lessThanOrEqualTo(2400));
    });

    test('本轮新增要不了那么多预算时份额让回老区', () {
      final existing = List.generate(
              40, (i) => '- [变更] 已固化事实 $i 描述文字若干字').join('\n');
      final merged = mergePinned(existing, '- [原话] 只有一句', 2400);
      expect(merged, contains('只有一句'));
      // 老区不该因为本轮只新增一行就被砍掉四分之一
      final keptOld = merged.split('\n').where((l) => l.contains('已固化事实'));
      expect(keptOld.length, greaterThan(30));
    });

    test('整区装不下时先淘汰终态与失败，原话与变更留住', () {
      final existing = [
        '- [原话] 不要重启机器',
        '- [变更] apt install nginx → +3/-1',
        '- [失败] 命令: apt install nginx | 退出码 100',
        '- [终态] 任务[成功] 结论: 已切换',
      ].join('\n');
      final capped = capPinned(existing, 60);
      expect(capped.length, lessThanOrEqualTo(60));
      expect(capped, isNot(contains('[终态]')));
      expect(capped, contains('不要重启机器'));
      expect(capped, contains('apt install nginx → +3/-1'));
    });

    test('淘汰后可重新落位：二次压缩仍能吸收新事实', () {
      // 这是 D2 的回归探针：第一轮把只读区填满，第二轮的新事实必须还能进去
      final first = mergePinned(
        '',
        List.generate(30, (i) => '- [原话] 第 $i 轮的用户约束内容较长一些').join('\n'),
        2400,
      );
      final second = mergePinned(first, '- [失败] 命令: systemctl restart nginx | 退出码 1', 2400);
      expect(second, contains('systemctl restart nginx'));
      expect(second.length, lessThanOrEqualTo(2400));
    });

    test('拼接时只读区恒在头部，兜底截断吃不掉事实', () {
      final merged = joinSummarySections('- [原话] 不要重启', '- 进展内容');
      expect(merged.startsWith(CompactionFacts.pinnedHeader), isTrue);
      final capped = clipSummaryHead(merged, 20);
      expect(capped, contains('不要重启'));
    });

    test('保头截断不劈开代理对', () {
      const emoji = '\u{1F600}';
      final capped = clipSummaryHead('a$emoji b', 2);
      expect(capped, 'a');
      expect(capped.runes.last, isNot(0xFFFD));
    });
  });

  group('阈值顺序', () {
    test('压缩触发线低于裁剪保险丝，压缩才是正常路径', () {
      expect(HistoryPolicy.compactionTokenRatio,
          lessThan(HistoryPolicy.tokenBudgetRatio));
      expect(HistoryPolicy.compactionTokenRatio, 0.8);
      expect(HistoryPolicy.tokenBudgetRatio, 0.9);
    });
  });

  group('D8 进展区 append-only 与全量重建', () {
    test('新进展追加在老进展后面，按行去重不翻倍', () {
      final appended = appendProgress(
        '已装 nginx\n证书待配',
        '证书待配\n已签发证书',
        1600,
      );
      // 重复行收敛为一条，顺序 = 老区在前 + 新区新增在后
      final lines = appended.split('\n');
      expect(lines.where((l) => l.contains('证书待配')), hasLength(1));
      expect(appended, startsWith('已装 nginx'));
      expect(appended, endsWith('已签发证书'));
    });

    test('附加行数恒定：append 不去重预算，重复行只收敛不删除', () {
      final appended = appendProgress(
        '阶段A完成\n阶段B完成',
        '阶段B完成\n阶段C完成',
        1600,
      );
      // 老区两行 + 新区净增一行 → 共 3 行
      expect(appended.split('\n'), hasLength(3));
    });

    test('老进展超预算：从最老整行开始淘汰，新区全部保留', () {
      // 老区 甲乙(2) + 丙丁(2)，新区 本轮新进展甲乙(7)。预算 12：
      // 全放下 = 2+1+2+1+7 = 13 > 12 → 最老的甲乙被淘汰，其余全留
      final appended = appendProgress(
        '甲乙\n丙丁',
        '本轮新进展甲乙',
        12,
      );
      // 新区行以「本轮新进展」开头，包含子串「进展」，不能凭 contains('甲乙')
      final lines = appended.split('\n');
      expect(lines.any((l) => l == '甲乙'), isFalse);
      expect(appended, contains('丙丁'));
      expect(appended, contains('本轮新进展甲乙'));
      expect(appended.length, lessThanOrEqualTo(12));
    });

    test('预算只够一部分：最新行优先，最老行先被淘汰', () {
      // 老区 老甲…(12) + 老丙(2)，新区 本轮新进展(5)。预算 15：
      // 全放下 = 12+1+2+1+5 = 21 > 15 → 从最新开始收，最老且最长的老甲被淘汰
      final appended = appendProgress(
        '老甲很长很长很长很长很长很长\n老丙',
        '本轮新进展',
        15,
      );
      expect(appended, isNot(contains('老甲')));
      expect(appended, contains('老丙'));
      expect(appended, contains('本轮新进展'));
      expect(appended.length, lessThanOrEqualTo(15));
    });

    test('本轮新增单行超预算：裁该行本身，不裁到空', () {
      final appended = appendProgress('', '${'长' * 500}\n有结果了', 30);
      expect(appended, isNotEmpty);
      expect(appended.length, lessThanOrEqualTo(30));
    });

    test('empty existing with empty added returns empty', () {
      expect(appendProgress('', '', 100), isEmpty);
    });

    test('needsRebuild：喂入全量窗口即为重建，modelInput 不影响', () {
      const base = CompactionFacts(modelInput: [
        CompactionInput(role: 'user', content: 'x')
      ]);
      expect(base.needsRebuild, isFalse);
      final withWindow = base.withRebuildWindow([
        ConvMessage.create(role: 'user', content: 'y'),
        ConvMessage.create(role: 'assistant', content: 'z'),
      ]);
      // 窗口一旦喂入就是重建：即使本轮新增（modelInput）非空，重建窗口是唯一输入
      expect(withWindow.needsRebuild, isTrue);
      expect(withWindow.effectiveModelInput, hasLength(2));
      final rebuilt = CompactionFacts(
        rebuildWindow: [ConvMessage.create(role: 'user', content: 'y')],
      );
      expect(rebuilt.needsRebuild, isTrue);
      expect(rebuilt.effectiveModelInput, hasLength(1));
    });
  });
}
