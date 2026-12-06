import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter_test/flutter_test.dart';
import 'package:ai_terminal/models/agent_memory.dart';
import 'package:ai_terminal/models/agent_model.dart';
import 'package:ai_terminal/models/ai_model_config.dart';
import 'package:ai_terminal/models/chat_session.dart';
import 'package:ai_terminal/models/token_usage.dart';
import 'package:ai_terminal/services/agent_engine.dart';
import 'package:ai_terminal/services/agent_tool.dart';
import 'package:ai_terminal/services/ai_service.dart';
import 'package:ai_terminal/services/command_executor.dart';
import 'package:ai_terminal/utils/tool_args_parser.dart';
import 'package:ai_terminal/utils/tool_call_accumulator.dart';

/// `provide_password` 的准入判定（P11）
///
/// 这个工具是模型**主动**向用户索要秘密。没有准入判定时，模型可以在任何
/// 时刻弹出"输入 sudo 密码" —— 而用户看到一个合情合理的密码框，很容易照填。
/// 密码进凭据库后，之后每次 sudo 都会自动应答。
void main() {
  group('provide_password 准入判定', () {
    test('准入被拒时不弹窗、直接返回原因', () async {
      var prompted = false;
      final tool = ProvidePasswordTool()
        ..sudoPasswordRequest = (_) async {
          prompted = true;
          return true;
        }
        ..sudoPasswordPrecondition = () => '当前没有命令因等待特权密码而失败，拒绝索取密码。';

      final result = await tool.execute(
        executor: _NoopExecutor(),
        args: const ToolArgs({}),
      );

      expect(prompted, isFalse, reason: '被拒时绝不能弹出密码框');
      expect(result.success, isFalse);
      expect(result.error, contains('拒绝索取密码'));
    });

    test('准入通过时正常弹窗', () async {
      var prompted = false;
      final tool = ProvidePasswordTool()
        ..sudoPasswordRequest = (_) async {
          prompted = true;
          return false; // 用户取消
        }
        ..sudoPasswordPrecondition = () => null;

      final result = await tool.execute(
        executor: _NoopExecutor(),
        args: const ToolArgs({}),
      );

      expect(prompted, isTrue);
      expect(result.success, isFalse);
      expect(result.error, contains('未提供密码'));
    });

    test('未注入判定时保持旧行为（向后兼容）', () async {
      var prompted = false;
      final tool = ProvidePasswordTool()
        ..sudoPasswordRequest = (_) async {
          prompted = true;
          return false;
        };

      final result = await tool.execute(
        executor: _NoopExecutor(),
        args: const ToolArgs({}),
      );

      expect(prompted, isTrue);
      expect(result.success, isFalse);
    });
  });

  // 引擎侧的两个条件，以及"跨任务归零"。工具层的用例只能证明"判定被调用"，
  // 证明不了判定本身对不对 —— 而这两条恰恰是 P11 的全部意义。
  group('引擎侧准入判定（P11）', () {
    AgentEngine newEngine() => AgentEngine(
          aiProvider: _NullProvider(),
          modelConfig: AIModelConfig(),
          memory: AgentMemory(),
        );

    test('没有真实 interactivePrompt 失败时拒绝', () {
      final engine = newEngine();
      engine.setSudoPassword(null);
      engine.lastCommandFailureKindForTest = null;

      expect(engine.providePasswordDenialForTest(), contains('拒绝索取密码'));
    });

    test('最近一次命令因密码提示失败 → 放行', () {
      final engine = newEngine();
      engine.setSudoPassword(null);
      engine.lastCommandFailureKindForTest = 'interactivePrompt';

      expect(engine.providePasswordDenialForTest(), isNull);
    });

    test('已配置密码 → 拒绝（重复索取毫无意义）', () {
      final engine = newEngine();
      engine.setSudoPassword('secret');
      engine.lastCommandFailureKindForTest = 'interactivePrompt';

      expect(engine.providePasswordDenialForTest(), contains('已配置'));
    });

    test('新任务归零：上一任务的失败状态不带进新任务', () {
      final engine = newEngine();
      engine.setSudoPassword(null);
      engine.lastCommandFailureKindForTest = 'interactivePrompt';
      expect(engine.providePasswordDenialForTest(), isNull,
          reason: '同一任务内应当放行');

      // restoreHistory 内部走 _resetTransientState（与 startTask 同一条路径）
      engine.restoreHistory(const []);

      expect(engine.lastCommandFailureKindForTest, isNull);
      expect(engine.providePasswordDenialForTest(), contains('拒绝索取密码'),
          reason: '上一轮用户取消了密码输入，新任务不能接着弹框');
    });
  });
}

class _NullProvider implements AIProvider {
  @override
  Future<Stream<String>> chatStream({
    required List<ChatMessage> history,
    required String prompt,
    required AIModelConfig config,
    String? systemPrompt,
    CancelToken? cancelToken,
    Duration? responseTimeout,
    List<Map<String, dynamic>>? tools,
    void Function(TokenUsage usage)? onUsage,
    void Function(String delta)? onReasoning,
    void Function(List<ToolCall> calls)? onToolCalls,
  }) async =>
      const Stream<String>.empty();
}

class _NoopExecutor implements CommandExecutor {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
