import 'package:flutter_test/flutter_test.dart';
import 'package:ai_terminal/services/agent_engine.dart';

/// 单任务硬上限（P10）
///
/// `maxSteps = 0` 的产品语义是"不设限"，但引擎必须有绝对上限：
/// 模型陷入"执行→失败→重试"时，无人看管的循环会持续消耗额度，
/// UI 上只表现为"任务一直在跑"，没有任何信号。
void main() {
  group('单任务硬上限', () {
    test('硬上限存在且是有限值', () {
      // 这条断言的价值不在数字本身，而在"有人把它删掉/改成 0"时会红
      expect(AgentEngine.hardMaxSteps, greaterThan(0));
      expect(AgentEngine.hardMaxSteps, greaterThanOrEqualTo(100),
          reason: '太小会把正常长链路任务（多主机逐台操作）误杀');
      expect(AgentEngine.hardMaxSteps, lessThanOrEqualTo(2000),
          reason: '太大等于没有上限，跑飞一次的成本仍然不可接受');
    });

    test('默认 maxSteps=0 仍表示"用户不设限"', () {
      // 语义在 _runReActLoop 里落地：0 → 取 hardMaxSteps。
      // 这里锁住"常量本身是有限的"，避免有人把它改成 0 让硬顶失效。
      expect(AgentEngine.hardMaxSteps.isFinite, isTrue);
      expect(AgentEngine.hardMaxSteps, isNot(0));
    });
  });
}
