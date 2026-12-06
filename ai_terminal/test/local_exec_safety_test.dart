import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:ai_terminal/services/command_executor.dart';
import 'package:ai_terminal/services/local_exec_tool.dart';
import 'package:ai_terminal/utils/tool_args_parser.dart';

/// 任何成员被触达都视为测试失败：blocked 命令必须在到达执行层之前被拒绝。
class _ExplodingExecutor implements CommandExecutor {
  @override
  bool get isConnected => throw StateError('blocked 命令不应触达 executor');

  @override
  Stream<String> get output => throw StateError('blocked 命令不应触达 executor');

  @override
  void execute(String command) =>
      throw StateError('blocked 命令不应触达 executor');

  @override
  Future<CommandResult> executeAndWait(
    String command, {
    Duration timeout = const Duration(seconds: 60),
    Completer<void>? cancelToken,
    String? sudoPassword,
    Future<String?> Function(String prompt)? onInteractivePrompt,
  }) async =>
      throw StateError('blocked 命令不应触达 executor');

  @override
  Future<CommandResult> writeFileViaPty({
    required String path,
    required Uint8List content,
    bool useSudo = false,
    Duration timeout = const Duration(seconds: 30),
    Completer<void>? cancelToken,
  }) async =>
      throw StateError('blocked 命令不应触达 executor');

  @override
  Future<String> runOnce(
    String command, {
    Duration timeout = const Duration(seconds: 5),
  }) async =>
      throw StateError('blocked 命令不应触达 executor');

  @override
  void writeToTerminal(String data) =>
      throw StateError('blocked 命令不应触达 executor');
}

void main() {
  // 安全审查 P2：local_exec 的 command 是任意 shell，过去只在审计里记一笔
  // 就交给 runner 执行，全部安全性压在"破坏性工具确认"上。
  group('LocalExecTool - blocked 命令拦截（P2 回归）', () {
    test('blocked 命令被拒绝，且不读取目录策略、不执行', () async {
      var policyLoaded = false;
      var runnerCalled = false;

      final tool = LocalExecTool(
        policyLoader: () {
          policyLoaded = true;
          throw StateError('blocked 命令不应读取目录策略');
        },
        runner: ({
          required String command,
          required String cwd,
          required shell,
          required Duration timeout,
          Completer<void>? cancelToken,
        }) async {
          runnerCalled = true;
          throw StateError('blocked 命令不应执行');
        },
      );

      final result = await tool.execute(
        executor: _ExplodingExecutor(),
        args: const ToolArgs({
          'command': 'rm -rf /',
          'cwd': '/tmp',
        }),
      );

      expect(result.success, isFalse);
      final text = '${result.error ?? ''}${result.output}';
      expect(text, contains('安全策略拦截'));

      // 关键顺序断言：拒绝必须发生在目录授权与执行之前
      expect(policyLoaded, isFalse);
      expect(runnerCalled, isFalse);
    });

    test('包装层变形的删根命令同样被拒绝', () async {
      var runnerCalled = false;
      final tool = LocalExecTool(
        policyLoader: () => throw StateError('不应读取目录策略'),
        runner: ({
          required String command,
          required String cwd,
          required shell,
          required Duration timeout,
          Completer<void>? cancelToken,
        }) async {
          runnerCalled = true;
          throw StateError('不应执行');
        },
      );

      for (final cmd in [
        'sudo rm -rf /',
        'env rm -rf /',
        '/bin/rm -rf /',
        'bash -c "rm -rf /"',
      ]) {
        final result = await tool.execute(
          executor: _ExplodingExecutor(),
          args: ToolArgs({'command': cmd, 'cwd': '/tmp'}),
        );
        expect(result.success, isFalse, reason: cmd);
        expect(runnerCalled, isFalse, reason: cmd);
      }
    });

    test('普通命令不会被误拦（进入目录策略阶段）', () async {
      var policyLoaded = false;
      final tool = LocalExecTool(
        policyLoader: () {
          policyLoaded = true;
          throw StateError('用于中断流程，断言点在这里');
        },
        runner: ({
          required String command,
          required String cwd,
          required shell,
          required Duration timeout,
          Completer<void>? cancelToken,
        }) async {
          throw StateError('不应执行');
        },
      );

      // policy 抛错被 execute 的调用链捕获或传播都不影响断言：
      // 只要 policyLoaded 为 true，就说明安全门控放行了。
      try {
        await tool.execute(
          executor: _ExplodingExecutor(),
          args: const ToolArgs({'command': 'ls -la', 'cwd': '/tmp'}),
        );
      } catch (_) {
        // 忽略
      }
      expect(policyLoaded, isTrue);
    });
  });
}
