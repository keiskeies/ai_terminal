import 'package:flutter_test/flutter_test.dart';
import 'package:ai_terminal/models/agent_permission_mode.dart';
import 'package:ai_terminal/services/agent_tool.dart';
import 'package:ai_terminal/services/mcp_models.dart';
import 'package:ai_terminal/services/mcp_tool_adapter.dart';
import 'package:ai_terminal/services/tool_orchestrator.dart';

class _FakeCaller implements McpToolCaller {
  @override
  Future<McpCallResult> callMcpTool(
    String serverId,
    String toolName,
    Map<String, dynamic> arguments,
  ) async =>
      const McpCallResult(isError: false, text: '');

  @override
  Future<String> readMcpResource(String serverId, String uri) async => '';

  @override
  Future<String> getMcpPrompt(
    String serverId,
    String name, {
    Map<String, String> arguments = const {},
  }) async =>
      '';

  @override
  McpServerRuntime? mcpRuntime(String serverId) => null;
}

McpToolAdapter _adapter({required bool readOnly, required bool destructive}) {
  return McpToolAdapter(
    caller: _FakeCaller(),
    serverId: 'srv',
    serverName: 'Srv',
    descriptor: McpToolDescriptor(
      name: 'do_thing',
      title: 'Do thing',
      description: 'does something',
      inputSchema: const {'type': 'object'},
      readOnly: readOnly,
      destructive: destructive,
      idempotent: false,
      openWorld: true,
    ),
  );
}

void main() {
  // 安全审查 P0-2：服务端自报 readOnly 不能作为本地权限判据。
  group('McpToolAdapter.kind - 不信任服务端自报只读', () {
    test('readOnly=true 且 destructive=false 也不再是 read', () {
      final tool = _adapter(readOnly: true, destructive: false);
      expect(tool.kind, isNot(ToolKind.read));
      expect(tool.isReadOnly, isFalse);
    });

    test('readOnly=true 且 destructive=true 归为 destructive', () {
      final tool = _adapter(readOnly: true, destructive: true);
      expect(tool.kind, ToolKind.destructive);
    });

    test('readOnly=false 且 destructive=false 归为 network（非只读）', () {
      final tool = _adapter(readOnly: false, destructive: false);
      expect(tool.kind, ToolKind.network);
      expect(tool.isReadOnly, isFalse);
    });

    test('自报 readOnly 不产生任何本地权限豁免', () {
      // readOnlyHint 只影响服务端自己的语义，本地不保留、不读取。
      // 这里断言的是"同一份声明，无论 readOnly 真假，kind 都不变"，
      // 防止将来有人把该 hint 重新接回权限判定。
      expect(_adapter(readOnly: true, destructive: false).kind, ToolKind.network);
      expect(_adapter(readOnly: false, destructive: false).kind, ToolKind.network);
      expect(_adapter(readOnly: true, destructive: false).isReadOnly, isFalse);
    });
  });

  group('ToolGate - 只读档拦截自报只读的 MCP 工具', () {
    test('声明 readOnly=true 的工具在只读档仍被拦截', () {
      final tool = _adapter(readOnly: true, destructive: false);
      final block = ToolGate.evaluate(
        toolName: tool.name,
        tool: tool,
        permissionMode: AgentPermissionMode.readOnly,
        allToolNames: () => [tool.name],
        visibleToolNames: () => [tool.name],
        isLocalSession: true,
      );
      expect(block, isNotNull);
      expect(block!.reason, ToolGateReason.readOnlyBlocked);
    });

    test('非破坏性 MCP 工具在非只读档放行门控', () {
      final tool = _adapter(readOnly: false, destructive: false);
      final block = ToolGate.evaluate(
        toolName: tool.name,
        tool: tool,
        permissionMode: AgentPermissionMode.auto,
        allToolNames: () => [tool.name],
        visibleToolNames: () => [tool.name],
        isLocalSession: true,
      );
      expect(block, isNull);
    });
  });
}
