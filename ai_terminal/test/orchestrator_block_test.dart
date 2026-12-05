import 'package:flutter_test/flutter_test.dart';
import 'package:ai_terminal/core/l10n_holder.dart';
import 'package:ai_terminal/services/agent_host_registry.dart';
import 'package:ai_terminal/services/command_executor.dart';
import 'package:ai_terminal/services/multi_host_executor.dart';

/// 验证编排通道的 blocked 拦截（优化方案 N1）。
///
/// 改造前：`exec_on` / `exec_batch` 的 `kind = orchestration` 既不在确认分支、
/// 也不进台账，而 `MultiHostExecutor` 里的 `SafetyGuard.check` 只决定
/// "并行还是串行"、没有拦截分支 —— 一条 blocked 级命令会在 N 台主机上
/// 静默执行。
///
/// **断言必须看 stderr 文案**：主机不存在时 success 也是 false、exitCode
/// 也是 -1，只看这两个字段无法区分"被拦截"与"主机没连上"，测试会假通过。
/// 统计 `getExecutor` 调用次数。
///
/// **为什么需要它**：`executeBatch` 和 `executeOn` 各有一道拦截，构成双保险。
/// 只看 stderr 文案无法区分是哪一层拦的 —— 删掉批量层后，命令走串行分支
/// 仍会被单机层拦住，stderr 一模一样，测试会假通过（实测确实如此）。
/// 用"有没有开始解析主机"来判定，才能精确测到每一层自己的拦截。
class _SpyRegistry extends AgentHostRegistry {
  int getExecutorCalls = 0;

  @override
  CommandExecutor? getExecutor(String hostId) {
    getExecutorCalls++;
    return null;
  }
}

void main() {
  final blockedMark = L10n.str.agentUiRiskBlocked;

  group('executeBatch 自身的拦截发生在解析主机之前', () {
    test('rm -rf / 完全不进入主机解析', () async {
      final spy = _SpyRegistry();
      final ex = MultiHostExecutor(spy);
      final results = await ex.executeBatch(['h1', 'h2', 'h3'], 'rm -rf /');
      expect(results.length, 3);
      expect(spy.getExecutorCalls, 0,
          reason: '拦截未生效：已经开始逐台解析主机');
      for (final r in results.values) {
        expect(r.stderr, contains(blockedMark));
      }
    });

    test('包装形态 sudo rm -rf / 同样拦', () async {
      final spy = _SpyRegistry();
      final ex = MultiHostExecutor(spy);
      await ex.executeBatch(['h1'], 'sudo rm -rf /');
      expect(spy.getExecutorCalls, 0);
    });

    test('mkfs 类命令拦', () async {
      final spy = _SpyRegistry();
      final ex = MultiHostExecutor(spy);
      await ex.executeBatch(['h1'], 'mkfs.ext4 /dev/sda1');
      expect(spy.getExecutorCalls, 0);
    });
  });

  group('executeOn 自身的拦截发生在解析主机之前', () {
    test('拦截返回错误结果，而不是"主机不存在"的 null', () async {
      final spy = _SpyRegistry();
      final ex = MultiHostExecutor(spy);
      final r = await ex.executeOn('h1', 'rm -rf /');
      expect(spy.getExecutorCalls, 0, reason: '拦截未生效：已经去取 executor');
      expect(r, isNotNull, reason: '拦截未生效，走到了主机解析分支');
      expect(r!.stderr, contains(blockedMark));
    });
  });

  group('正常命令不受影响', () {
    test('只读命令不返回拦截错误（主机不存在 → null）', () async {
      final ex = MultiHostExecutor(AgentHostRegistry());
      final r = await ex.executeOn('h1', 'ls -la');
      // 只读命令不该被拦，应继续走到主机解析 → 该主机不存在 → null
      expect(r, isNull, reason: '只读命令被误拦');
    });

    test('普通写命令不返回拦截错误', () async {
      final ex = MultiHostExecutor(AgentHostRegistry());
      final r = await ex.executeOn('h1', 'systemctl restart nginx');
      expect(r, isNull, reason: '普通写命令被误拦');
    });

    test('批量入口对只读命令会去解析主机（说明未拦截）', () async {
      final spy = _SpyRegistry();
      final ex = MultiHostExecutor(spy);
      final results = await ex.executeBatch(['h1'], 'ls -la');
      expect(spy.getExecutorCalls, greaterThan(0),
          reason: '只读命令被误拦，应在正常路径上解析主机');
      expect(results['h1'], isNotNull);
      expect(results['h1']!.stderr, isNot(contains(blockedMark)));
    });
  });
}
