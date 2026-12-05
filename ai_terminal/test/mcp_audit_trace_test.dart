// MCP 工具调用的审计留痕（P3）。
//
// 目的：`trustAnnotations` 只反映**当前**配置。用户事后关掉授权后，
// 历史调用就无法证明当时是"授权放行"还是"越权执行"。审计是唯一凭证，
// 所以这几条测试盯的是"记录写进去了、写了授权状态、且没把整页返回塞进去"。
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:ai_terminal/services/agent_tool.dart';
import 'package:ai_terminal/services/command_executor.dart';
import 'package:ai_terminal/services/daos.dart';
import 'package:ai_terminal/services/mcp_models.dart';
import 'package:ai_terminal/services/mcp_tool_adapter.dart';
import 'package:ai_terminal/utils/tool_args_parser.dart';

class _ReplyingCaller implements McpToolCaller {
  _ReplyingCaller({this.text = 'ok', this.isError = false});

  final String text;
  final bool isError;

  @override
  Future<McpCallResult> callMcpTool(
    String serverId,
    String toolName,
    Map<String, dynamic> arguments,
  ) async =>
      McpCallResult(isError: isError, text: text);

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

class _NoopExecutor implements CommandExecutor {
  @override
  bool get isConnected => true;

  @override
  Stream<String> get output => const Stream.empty();

  @override
  void execute(String command) {}

  @override
  void writeToTerminal(String data) {}

  @override
  Future<CommandResult> executeAndWait(
    String command, {
    Duration timeout = const Duration(seconds: 60),
    Completer<void>? cancelToken,
    String? sudoPassword,
    Future<String?> Function(String prompt)? onInteractivePrompt,
  }) async =>
      CommandResult(
        stdout: '',
        stderr: '',
        exitCode: 0,
        duration: Duration.zero,
      );

  @override
  Future<String> runOnce(
    String command, {
    Duration timeout = const Duration(seconds: 5),
  }) async =>
      '';

  @override
  Future<CommandResult> writeFileViaPty({
    required String path,
    required Uint8List content,
    bool useSudo = false,
    Duration timeout = const Duration(seconds: 30),
    Completer<void>? cancelToken,
  }) async =>
      CommandResult(
        stdout: '',
        stderr: '',
        exitCode: 0,
        duration: Duration.zero,
      );
}

McpToolAdapter _tool({
  required String name,
  required bool trusted,
  String reply = 'ok',
  bool isError = false,
}) =>
    McpToolAdapter(
      caller: _ReplyingCaller(text: reply, isError: isError),
      serverId: 'srv',
      serverName: 'Srv',
      trusted: trusted,
      descriptor: McpToolDescriptor(
        name: name,
        title: name,
        description: '',
        inputSchema: const {'type': 'object'},
        readOnly: false,
        destructive: false,
        idempotent: false,
        openWorld: true,
      ),
    );

Map<String, dynamic>? _latestAuditFor(String toolName) {
  // 缓存是全局静态的，用唯一工具名筛，避免受其它用例干扰
  final rows = AuditLogsDao.getCachedLogsForHost(
    McpToolAdapter.auditHostId,
    limit: 200,
  );
  final hits = rows
      .where((r) => (r['command'] as String? ?? '').contains(toolName))
      .toList();
  return hits.isEmpty ? null : hits.last;
}

Future<ToolResult> _run(McpToolAdapter tool) => tool.execute(
      executor: _NoopExecutor(),
      args: ToolArgs.empty,
    );

void main() {
  test('未授权调用 → 审计记下"未授权，注解不采信"', () async {
    const name = 'audit_probe_untrusted';
    final result = await _run(_tool(name: name, trusted: false));
    expect(result.success, isTrue);

    final row = _latestAuditFor(name);
    expect(row, isNotNull, reason: 'MCP 调用必须留下审计痕迹');
    expect(row!['command'], contains(name));
    expect(row['command'], contains('未授权'));
    expect(row['safetyLevel'], 'info');
    expect(row['executed'], isTrue);
    expect(row['hostId'], McpToolAdapter.auditHostId);
  });

  test('已授权调用 → 审计记下"用户已授权该服务器注解"', () async {
    const name = 'audit_probe_trusted';
    await _run(_tool(name: name, trusted: true));

    final row = _latestAuditFor(name);
    expect(row, isNotNull);
    expect(row!['command'], contains('用户已授权'));
  });

  test('审计不记录入参（入参常直接是凭据）', () async {
    const name = 'audit_probe_noargs';
    await _tool(name: name, trusted: false).execute(
      executor: _NoopExecutor(),
      args: const ToolArgs({'json': '{"api_key":"sk-should-not-appear"}'}),
    );

    final row = _latestAuditFor(name);
    expect(row, isNotNull);
    expect(
      row!['command'],
      isNot(contains('sk-should-not-appear')),
      reason: '入参进审计等于把凭据明文落盘，SecretRedactor 覆盖不了任意 JSON',
    );
    expect(row['output'], isNot(contains('sk-should-not-appear')));
  });

  test('调用失败 → 审计记 executed=false（区分"发起过"与"成功"）', () async {
    const name = 'audit_probe_failed';
    final result = await _run(_tool(
      name: name,
      trusted: false,
      reply: 'boom',
      isError: true,
    ));
    expect(result.success, isFalse);

    final row = _latestAuditFor(name);
    expect(row, isNotNull, reason: '失败的调用同样要留痕');
    expect(row!['executed'], isFalse);
  });

  test('超长返回被截断，不撑爆审计表', () async {
    const name = 'audit_probe_big';
    await _run(_tool(name: name, trusted: false, reply: 'x' * 5000));

    final row = _latestAuditFor(name);
    expect(row, isNotNull);
    expect((row!['output'] as String).length, lessThan(2200));
    expect(row['output'], endsWith('…'));
  });
}
