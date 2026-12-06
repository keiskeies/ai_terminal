import 'package:flutter_test/flutter_test.dart';
import 'package:ai_terminal/services/agent_tool.dart';
import 'package:ai_terminal/services/command_executor.dart';
import 'package:ai_terminal/utils/tool_args_parser.dart';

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
}

class _NoopExecutor implements CommandExecutor {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
