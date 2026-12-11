import 'package:flutter_test/flutter_test.dart';
import 'package:ai_terminal/services/agent_tool.dart';
import 'package:ai_terminal/services/multi_host_executor.dart';
import 'package:ai_terminal/services/agent_host_registry.dart';
import 'package:ai_terminal/services/file_sync_service.dart';
import 'package:ai_terminal/services/workflow_tools.dart';

/// `AgentTool.mutatesTarget` 的判定矩阵（P5 的闸口判据）
///
/// 引擎在工具执行前用它决定"要不要过封网期"。判错的两个方向都危险：
/// - 该拦的漏了 → 封网期里换个工具就能改生产
/// - 不该拦的拦了 → 封网期里连日志都取不回来，用户会去关掉整个功能
void main() {
  final registry = AgentHostRegistry();
  final multi = MultiHostExecutor(registry);

  tearDownAll(() => registry.dispose());

  group('修改目标环境的工具 → true', () {
    test('写入类', () {
      expect(FileWriteTool().mutatesTarget, isTrue);
      expect(FilePatchTool().mutatesTarget, isTrue);
    });

    test('上传/同步类', () {
      expect(SftpUploadTool().mutatesTarget, isTrue);
      expect(UploadToTool(multi).mutatesTarget, isTrue);
      expect(BroadcastUploadTool(multi).mutatesTarget, isTrue);
      expect(FileSyncTool(FileSyncService()).mutatesTarget, isTrue);
    });

    test('作业与编排执行类', () {
      expect(JobStartTool().mutatesTarget, isTrue);
      expect(JobCancelTool().mutatesTarget, isTrue);
      expect(RolloutExecuteTool(multi).mutatesTarget, isTrue);
    });
  });

  group('取回/凭据/命令级判定的工具 → false', () {
    test('取回类：写的是本地副本，不改远程', () {
      expect(SftpDownloadTool().mutatesTarget, isFalse);
      expect(CollectFileTool(multi).mutatesTarget, isFalse);
    });

    test('凭据类：写本机凭据库，且是为执行服务的', () {
      expect(ProvidePasswordTool().mutatesTarget, isFalse);
    });

    test('命令级判定类：内部逐条定级，不能按工具级一刀切', () {
      // 拦了会把 `exec_on web1 "tail -n 20 app.log"` 也拒掉
      expect(ExecOnTool(multi).mutatesTarget, isFalse);
      expect(ExecBatchTool(multi).mutatesTarget, isFalse);
      // runbook_run 的 kind 是 write（模板确实可能改生产），但它内部已按
      // SafetyGuard 给模板命令定级并自查封网期。若这里落到基类的 kind 判定
      // 上，封网期里连 `df -h` 这种只读模板都会被引擎拒掉，工具自己的
      // checkCommand 与"只读模板仍可执行"的提示全成废话。
      expect(RunbookRunTool().mutatesTarget, isFalse);
    });

    test('只读工具', () {
      expect(SftpFileReadTool().mutatesTarget, isFalse);
      expect(MultiGrepTool(multi).mutatesTarget, isFalse);
      expect(DiffFilesTool(multi).mutatesTarget, isFalse);
      expect(HostProfileTool().mutatesTarget, isFalse);
      expect(HostDiffTool().mutatesTarget, isFalse);
      expect(ChangeHistoryTool().mutatesTarget, isFalse);
      expect(VerifyTool().mutatesTarget, isFalse);
      expect(JobStatusTool().mutatesTarget, isFalse);
      expect(JobLogsTool().mutatesTarget, isFalse);
      expect(JobListTool().mutatesTarget, isFalse);
      expect(RolloutPlanTool(multi).mutatesTarget, isFalse);
      expect(CertMonitorTool().mutatesTarget, isFalse);
    });
  });
}
