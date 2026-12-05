// 工具能力矩阵（优化方案 §5）—— 四维判定的回归测试。
//
// 锁住三件事：
//   1. 编排工具（exec_on / exec_batch）在 ask / auto 档必须确认（修 N1）
//   2. 覆盖且不备份的写入工具在 auto 档仍要确认（修 N2），
//      而有备份的写入可在 auto 档免确认
//   3. MCP 授权通道行为不回退
import 'package:flutter_test/flutter_test.dart';
import 'package:ai_terminal/models/agent_permission_mode.dart';
import 'package:ai_terminal/core/permission_policy.dart';
import 'package:ai_terminal/services/agent_host_registry.dart';
import 'package:ai_terminal/services/agent_tool.dart';
import 'package:ai_terminal/services/command_executor.dart';
import 'package:ai_terminal/services/file_sync_service.dart';
import 'package:ai_terminal/services/local_file_tools.dart';
import 'package:ai_terminal/services/mcp_models.dart';
import 'package:ai_terminal/services/mcp_tool_adapter.dart';
import 'package:ai_terminal/services/multi_host_executor.dart';
import 'package:ai_terminal/services/tool_capabilities.dart';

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

McpToolAdapter _mcp({
  required bool readOnly,
  required bool destructive,
  required bool trusted,
}) =>
    McpToolAdapter(
      caller: _FakeCaller(),
      serverId: 'srv',
      serverName: 'Srv',
      trusted: trusted,
      descriptor: McpToolDescriptor(
        name: 'do_thing',
        title: 'do_thing',
        description: '',
        inputSchema: const {'type': 'object'},
        readOnly: readOnly,
        destructive: destructive,
        idempotent: false,
        openWorld: true,
      ),
    );

void main() {
  final multi = MultiHostExecutor(AgentHostRegistry());

  group('B-1 编排工具在 ask / auto 档必须确认（修 N1）', () {
    for (final tool in <AgentTool>[
      ExecBatchTool(multi),
      ExecOnTool(multi),
    ]) {
      test('${tool.name} requiresConfirm', () {
        expect(tool.requiresConfirmBeforeRun, isTrue);
      });

      test('${tool.name} 在 ask 档确认', () {
        expect(toolNeedsConfirm(tool.capabilities, AgentPermissionMode.ask),
            isTrue);
      });

      test('${tool.name} 在 auto 档确认（可逆性未知）', () {
        expect(toolNeedsConfirm(tool.capabilities, AgentPermissionMode.auto),
            isTrue);
      });

      test('${tool.name} 在只读档被 gate 拦', () {
        expect(tool.isReadOnly, isFalse);
      });
    }
  });

  group('B-4 覆盖型写入必须确认', () {
    final tools = <AgentTool>[
      SftpUploadTool(),
      SftpDownloadTool(),
      UploadToTool(multi),
      BroadcastUploadTool(multi),
    ];
    for (final tool in tools) {
      test('${tool.name} requiresConfirm', () {
        expect(tool.requiresConfirmBeforeRun, isTrue);
      });

      test('${tool.name} 可逆性为 none（明确不备份）', () {
        expect(tool.capabilities.reversibility, Reversibility.none);
      });

      test('${tool.name} 在 auto 档仍确认', () {
        expect(toolNeedsConfirm(tool.capabilities, AgentPermissionMode.auto),
            isTrue);
      });
    }
  });

  group('B-5 / B-6 auto 档按可逆性分流', () {
    test('file_write 有备份 → auto 档免确认', () {
      final t = FileWriteTool();
      expect(t.capabilities.reversibility, Reversibility.full);
      expect(toolNeedsConfirm(t.capabilities, AgentPermissionMode.auto),
          isFalse);
    });

    test('file_patch 有备份 → auto 档免确认', () {
      expect(
        toolNeedsConfirm(
            FilePatchTool().capabilities, AgentPermissionMode.auto),
        isFalse,
      );
    });

    test('本机文件工具可逆性全为 full（走备份/回收区）', () {
      for (final t in <AgentTool>[
        LocalFileWriteTool(),
        LocalFilePatchTool(),
        LocalFileMoveTool(),
        LocalFileDeleteTool(),
      ]) {
        expect(t.capabilities.reversibility, Reversibility.full,
            reason: t.name);
      }
    });

    test('file_sync 部分可逆 → auto 档仍确认', () {
      expect(
        toolNeedsConfirm(FileSyncTool(FileSyncService()).capabilities, AgentPermissionMode.auto),
        isTrue,
      );
    });

    test('ask 档对任何 requiresConfirm 的工具都要确认', () {
      for (final t in <AgentTool>[
        FileWriteTool(),
        SftpUploadTool(),
        ExecBatchTool(multi),
      ]) {
        expect(toolNeedsConfirm(t.capabilities, AgentPermissionMode.ask),
            isTrue,
            reason: t.name);
      }
    });

    test('fullAuto 档一律免确认', () {
      for (final mode in [AgentPermissionMode.fullAuto]) {
        for (final t in <AgentTool>[
          FileWriteTool(),
          SftpUploadTool(),
          ExecBatchTool(multi),
        ]) {
          expect(toolNeedsConfirm(t.capabilities, mode), isFalse,
              reason: t.name);
        }
      }
    });
  });

  group('B-7 旧 getter 与新矩阵逐项一致', () {
    final tools = <AgentTool>[
      FileWriteTool(),
      FilePatchTool(),
      SftpUploadTool(),
      SftpDownloadTool(),
      UploadToTool(multi),
      BroadcastUploadTool(multi),
      FileSyncTool(FileSyncService()),
      ProvidePasswordTool(),
      LocalFileWriteTool(),
      LocalFilePatchTool(),
      LocalFileMoveTool(),
      LocalFileDeleteTool(),
      ExecBatchTool(multi),
      ExecOnTool(multi),
    ];
    for (final t in tools) {
      test('${t.name} 三个派生 getter 与矩阵一致', () {
        expect(t.isReadOnly, !t.capabilities.blocksInReadOnly, reason: t.name);
        expect(t.readOnlyModeAllowed, t.isReadOnly, reason: t.name);
        expect(t.requiresConfirmBeforeRun, t.capabilities.requiresConfirm,
            reason: t.name);
        expect(t.recordsChanges, t.capabilities.recordsChange, reason: t.name);
      });
    }

    test('orchestration 不补记文件台账（避免被误记为 local 文件变更）', () {
      expect(ExecBatchTool(multi).recordsChanges, isFalse);
      expect(ExecOnTool(multi).recordsChanges, isFalse);
    });
  });

  group('B-8 MCP 授权通道不回退', () {
    test('未授权：自报只读也不放行只读档', () {
      final t = _mcp(readOnly: true, destructive: false, trusted: false);
      expect(t.capabilities.blocksInReadOnly, isTrue);
      expect(t.readOnlyModeAllowed, isFalse);
    });

    test('未授权：自报非破坏也必须确认', () {
      final t = _mcp(readOnly: true, destructive: false, trusted: false);
      expect(t.requiresConfirmBeforeRun, isTrue);
      expect(toolNeedsConfirm(t.capabilities, AgentPermissionMode.auto), isTrue);
    });

    test('已授权 + 自报只读 → 只读档放行、免确认', () {
      final t = _mcp(readOnly: true, destructive: false, trusted: true);
      expect(t.readOnlyModeAllowed, isTrue);
      expect(t.requiresConfirmBeforeRun, isFalse);
    });

    test('已授权 + 自报破坏 → 永远确认', () {
      final t = _mcp(readOnly: false, destructive: true, trusted: true);
      expect(t.requiresConfirmBeforeRun, isTrue);
      expect(toolNeedsConfirm(t.capabilities, AgentPermissionMode.auto), isTrue);
    });

    test('授权不改变可逆性：MCP 始终 unknown / none', () {
      expect(_mcp(readOnly: false, destructive: false, trusted: true)
          .capabilities
          .reversibility, Reversibility.unknown);
      expect(
          _mcp(readOnly: true, destructive: false, trusted: true)
              .capabilities
              .reversibility,
          Reversibility.none);
    });

    test('MCP 工具不进文件变更台账', () {
      expect(_mcp(readOnly: false, destructive: true, trusted: true).recordsChanges,
          isFalse);
    });
  });

  group('矩阵本身的自洽性', () {
    test('每个 kind 都有显式默认值（switch 穷尽）', () {
      for (final kind in ToolKind.values) {
        final c = ToolCapabilities.forKind(kind);
        // read 是唯一允许在只读档放行的 kind
        expect(c.blocksInReadOnly, kind != ToolKind.read, reason: '$kind');
      }
    });

    test('write / destructive / orchestration 都必须确认', () {
      for (final kind in [
        ToolKind.write,
        ToolKind.destructive,
        ToolKind.orchestration,
      ]) {
        expect(ToolCapabilities.forKind(kind).requiresConfirm, isTrue,
            reason: '$kind');
      }
    });
  });
}
