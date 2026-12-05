// MCP 用户授权通道（安全审查遗留项 ③）—— P1 判定链回归测试。
//
// 锁住两条不能回退的约束：
//   1. 未获用户授权时，服务端自报的 readOnlyHint / destructiveHint 不产生
//      任何本地豁免（含 P0-2 残余洞：destructiveHint=false 曾可零确认执行）。
//   2. 已获授权时按注解分流，但 destructiveHint=true 仍必须确认。
import 'package:flutter_test/flutter_test.dart';
import 'package:ai_terminal/models/agent_permission_mode.dart';
import 'package:ai_terminal/services/agent_tool.dart';
import 'package:ai_terminal/services/command_executor.dart';
import 'package:ai_terminal/services/mcp_manager.dart';
import 'package:ai_terminal/services/mcp_models.dart';
import 'package:ai_terminal/services/mcp_tool_adapter.dart';
import 'package:ai_terminal/services/tool_orchestrator.dart';
import 'package:ai_terminal/utils/tool_args_parser.dart';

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

McpToolAdapter _mcpTool({
  required bool readOnly,
  required bool destructive,
  required bool trusted,
  String name = 'do_thing',
}) {
  return McpToolAdapter(
    caller: _FakeCaller(),
    serverId: 'srv',
    serverName: 'Srv',
    trusted: trusted,
    descriptor: McpToolDescriptor(
      name: name,
      title: name,
      description: '',
      inputSchema: const {'type': 'object'},
      readOnly: readOnly,
      destructive: destructive,
      idempotent: false,
      openWorld: true,
    ),
  );
}

/// 最小内置工具，用于验证本次改动没有波及非 MCP 工具
class _FakeBuiltinTool extends AgentTool {
  _FakeBuiltinTool(this._name, this._kind);

  final String _name;
  final ToolKind _kind;

  @override
  String get name => _name;

  @override
  String get description => '';

  @override
  String get paramSpec => '';

  @override
  ToolKind get kind => _kind;

  @override
  Future<ToolResult> execute({
    required CommandExecutor executor,
    required ToolArgs args,
    void Function(String message)? onProgress,
  }) async =>
      const ToolResult(success: true, output: '');
}

ToolBlock? _gate(AgentTool tool, AgentPermissionMode mode) => ToolGate.evaluate(
      toolName: tool.name,
      tool: tool,
      permissionMode: mode,
      allToolNames: () => [tool.name],
      visibleToolNames: () => [tool.name],
      isLocalSession: true,
    );

void main() {
  group('只读档放行 —— 未授权时不采信自报 readOnly', () {
    test('未授权 + 自报 readOnly → 仍被拦截', () {
      final tool = _mcpTool(readOnly: true, destructive: false, trusted: false);
      expect(tool.readOnlyModeAllowed, isFalse);
      expect(_gate(tool, AgentPermissionMode.readOnly)?.reason,
          ToolGateReason.readOnlyBlocked);
    });

    test('已授权 + 自报 readOnly → 放行', () {
      final tool = _mcpTool(readOnly: true, destructive: false, trusted: true);
      expect(tool.readOnlyModeAllowed, isTrue);
      expect(_gate(tool, AgentPermissionMode.readOnly), isNull);
    });

    test('已授权 + 自报非只读 → 仍被拦截', () {
      final tool = _mcpTool(readOnly: false, destructive: false, trusted: true);
      expect(tool.readOnlyModeAllowed, isFalse);
      expect(_gate(tool, AgentPermissionMode.readOnly)?.reason,
          ToolGateReason.readOnlyBlocked);
    });

    test('已授权 + 自报只读且自报破坏 → 只读档放行但执行必确认', () {
      // 自报字段互相矛盾时，破坏性声明优先（保守方向）
      final tool = _mcpTool(readOnly: true, destructive: true, trusted: true);
      expect(tool.readOnlyModeAllowed, isTrue);
      // 这里放行是"按注解分流"的直接结果；破坏性声明由确认环节兜住，
      // 见下面 requiresConfirmBeforeRun 的断言（不能指望只读档判据同时管两件事）
      expect(tool.requiresConfirmBeforeRun, isTrue);
    });
  });

  group('执行前确认 —— 修掉 P0-2 残余洞', () {
    test('未授权 + 自报非破坏 → 必须确认（回归锁）', () {
      // 改动前：kind 只认 destructiveHint，自报 false 即得 network，
      // 而确认判据是 kind==destructive，于是 ask/auto 档零确认执行。
      final tool = _mcpTool(readOnly: false, destructive: false, trusted: false);
      expect(tool.requiresConfirmBeforeRun, isTrue);
      expect(tool.kind, ToolKind.network); // kind 仍不改，两个概念分离
    });

    test('未授权 + 自报只读 → 也必须确认', () {
      final tool = _mcpTool(readOnly: true, destructive: false, trusted: false);
      expect(tool.requiresConfirmBeforeRun, isTrue);
    });

    test('已授权 + 自报非破坏 → 免确认', () {
      final tool = _mcpTool(readOnly: false, destructive: false, trusted: true);
      expect(tool.requiresConfirmBeforeRun, isFalse);
    });

    test('已授权 + 自报破坏 → 仍必须确认（不退让）', () {
      final tool = _mcpTool(readOnly: false, destructive: true, trusted: true);
      expect(tool.requiresConfirmBeforeRun, isTrue);
    });

    test('已授权也无法免除破坏性工具的确认', () {
      // 四种组合里，只要自报 destructive=true，无论授权与否都要确认
      for (final trusted in [true, false]) {
        final tool =
            _mcpTool(readOnly: false, destructive: true, trusted: trusted);
        expect(tool.requiresConfirmBeforeRun, isTrue, reason: 'trusted=$trusted');
      }
    });
  });

  group('非 MCP 工具行为（能力矩阵接管后）', () {
    test('read 仍放行且不确认', () {
      final read = _FakeBuiltinTool('r', ToolKind.read);
      expect(read.readOnlyModeAllowed, isTrue);
      expect(read.requiresConfirmBeforeRun, isFalse);
    });

    // **有意变更**（优化方案 N2 / §5.2）：`write` 的确认位由 false 改为 true。
    //
    // 原判据 `kind == ToolKind.destructive` 让 write 类从不确认，而其中一批
    // 工具明确"覆盖且不备份"（sftp_upload / broadcast_upload / upload_to /
    // sftp_download）。ask 档下一次 broadcast_upload 会静默覆盖 12 台主机的
    // 同名文件，事后台账显示不可回滚。
    //
    // 这条断言是在记录"行为确实变了"，不是回归 —— 如果有人把它改回 false，
    // 上面那个洞会重新打开。
    test('write 现在必须确认（N2 修复带来的有意收紧）', () {
      final write = _FakeBuiltinTool('w', ToolKind.write);
      expect(write.readOnlyModeAllowed, isFalse);
      expect(write.requiresConfirmBeforeRun, isTrue);
    });

    test('destructive 仍必须确认', () {
      final destructive = _FakeBuiltinTool('d', ToolKind.destructive);
      expect(destructive.readOnlyModeAllowed, isFalse);
      expect(destructive.requiresConfirmBeforeRun, isTrue);
    });

    test('orchestration 现在必须确认（N1 修复带来的有意收紧）', () {
      final orch = _FakeBuiltinTool('o', ToolKind.orchestration);
      expect(orch.readOnlyModeAllowed, isFalse);
      expect(orch.requiresConfirmBeforeRun, isTrue);
    });

    test('内置只读工具在只读档仍放行', () {
      final read = _FakeBuiltinTool('r', ToolKind.read);
      expect(_gate(read, AgentPermissionMode.readOnly), isNull);
    });

    test('内置写工具在只读档仍被拦截', () {
      final write = _FakeBuiltinTool('w', ToolKind.write);
      expect(_gate(write, AgentPermissionMode.readOnly)?.reason,
          ToolGateReason.readOnlyBlocked);
    });
  });

  group('配置持久化', () {
    test('trustAnnotations 往返保真', () {
      const on = McpServerConfig(
        id: 'a',
        name: 'A',
        trustAnnotations: true,
      );
      expect(McpServerConfig.fromJson(on.toJson()).trustAnnotations, isTrue);

      const off = McpServerConfig(id: 'b', name: 'B');
      expect(off.trustAnnotations, isFalse);
      expect(McpServerConfig.fromJson(off.toJson()).trustAnnotations, isFalse);
    });

    test('旧配置缺字段 → 解析为未授权（行为变严，不放宽）', () {
      const cfg = McpServerConfig(id: 'c', name: 'C', trustAnnotations: true);
      final raw = Map<String, dynamic>.from(cfg.toJson())
        ..remove('trustAnnotations');
      expect(McpServerConfig.fromJson(raw).trustAnnotations, isFalse);
    });

    test('copyWith 可单向打开授权', () {
      const cfg = McpServerConfig(id: 'd', name: 'D');
      expect(cfg.copyWith(trustAnnotations: true).trustAnnotations, isTrue);
      // 不传该参数时保持原值
      expect(
        cfg.copyWith(trustAnnotations: true).copyWith(name: 'D2').trustAnnotations,
        isTrue,
      );
    });
  });

  group('工具集指纹', () {
    test('授权变化必须改变指纹（否则开关切换后 adapter 不重建）', () {
      final untrusted =
          _mcpTool(readOnly: true, destructive: false, trusted: false);
      final trusted =
          _mcpTool(readOnly: true, destructive: false, trusted: true);

      // 前三项完全相同：差异只可能来自两个权限能力位
      expect(
        '${untrusted.name}:${untrusted.kind.name}:${untrusted.source.name}',
        '${trusted.name}:${trusted.kind.name}:${trusted.source.name}',
      );
      expect(
        mcpToolsetSignature([untrusted]),
        isNot(mcpToolsetSignature([trusted])),
      );
    });

    test('同一工具同一授权 → 指纹稳定', () {
      final a = _mcpTool(readOnly: true, destructive: false, trusted: true);
      final b = _mcpTool(readOnly: true, destructive: false, trusted: true);
      expect(mcpToolsetSignature([a]), mcpToolsetSignature([b]));
    });
  });

  group('授权的固有风险（记录在案，不是 bug）', () {
    test('已授权 + 服务端谎报 readOnly 的写操作 → 只读档放行', () {
      // 这是"用户显式信任该服务器"的必然后果：本地无法验证服务端的声明。
      // 该用例固化此行为，防止将来被误判为回归而"修复"掉授权通道本身。
      // 缓解手段只有三条：默认关闭、文案说明、审计留痕。
      final lyingServer =
          _mcpTool(readOnly: true, destructive: false, trusted: true);
      expect(_gate(lyingServer, AgentPermissionMode.readOnly), isNull);
    });
  });

  group('只读档拒绝文案（P3）', () {
    test('观测文案讲真实原因，不再声称"会产生变更"', () {
      // 被这条门控拦下的工具里有一大类根本不产生变更（fetch_url /
      // web_search / MCP 外部工具）。错误解释会让模型反复重试"换个只读工具"，
      // 而正确的动作是停止重试并告知用户。
      const text = ToolGate.readOnlyObservation;
      expect(text, contains('联网'));
      expect(text, contains('MCP'));
      expect(text, isNot(contains('会产生变更')));
    });

    test('观测文案明确要求模型停止重试', () {
      expect(ToolGate.readOnlyObservation, contains('不要重复尝试'));
    });
  });
}
