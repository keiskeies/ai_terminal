import '../core/command_profile.dart';
import '../core/safety_guard.dart';
import '../core/ui_text.dart';
import '../models/change_record.dart';
import '../services/change_record_service.dart';
import '../services/reversibility.dart';
import '../services/tool_capabilities.dart';

/// 面向用户的危险命令影响说明
class RiskExplanation {
  final String impact;
  final String? reason;
  final String? rollbackCommand;
  final bool canRollback;

  /// 还原方式说明（工具用）。null 时 UI 回落到"无自动回滚，建议先快照"。
  ///
  /// 工具没有 shell 回滚命令（还原走变更台账的备份/回收区），把提示塞进
  /// [rollbackCommand] 会显示一条并不存在的 shell 命令。
  final String? restoreHint;

  /// 可逆性判定（§6）。null 表示这条说明没有做判定（例如未登记的工具）。
  ///
  /// 与 [canRollback] 的区别：`canRollback` 只说"有没有一条回滚命令"，
  /// 而这里回答"改完还能不能回到原样" —— 两件事，别混用。
  final ReversibilityVerdict? reversibility;

  const RiskExplanation({
    required this.impact,
    this.reason,
    this.rollbackCommand,
    this.canRollback = false,
    this.restoreHint,
    this.reversibility,
  });
}

class RiskExplainer {
  /// 是否属于会改变服务器状态的命令（不含纯查询）
  ///
  /// 不能用 `inferType(command) != ChangeType.other`：`inferType` 加了结构化
  /// 兜底后，`changesService`（不知道是 start 还是 stop）会落到 `other` ——
  /// 说"other = 不变更"就不再成立，`env rm -rf /` 会被误判为只读。
  /// 改为直接读剖析层的 [CommandProfile.isMutating]。
  static bool isMutating(String command) =>
      CommandAnalyzer.analyze(command).isMutating;

  /// 命令块是否需要在界面上展示影响说明。
  ///
  /// 加可逆性这一条的原因：`./deploy.sh --apply` 这类**未知程序**没有可见的
  /// 变更特征（`isMutating == false`），但它的可逆性判不出来。只看 `isMutating`
  /// 会让这种命令一块说明都没有 —— 用户看到一个"无害"的绿色块，实际是个黑盒。
  /// 是否需要给这条命令渲染影响面板。
  ///
  /// **只接受 shell 命令**。工具调用的展示串（`local_file_read\n  path: …`）
  /// 不是 shell 语法：交给剖析器只会得到"未知程序 → 不确定"，于是每次只读
  /// 工具调用都挂一块风险面板。工具块该看自己的快照（见 `AgentCommandBlock`）。
  static bool needsImpactPanel(String command) {
    if (isMutating(command)) return true;
    return ReversibilityAssessor.forCommand(command).applicable;
  }

  static RiskExplanation explain(String command) {
    final level = SafetyGuard.check(command);
    final type = ChangeRecordService.inferType(command);
    final rollback = ChangeRecordService.buildRollbackCommand(command, type);
    return RiskExplanation(
      impact: _impactFor(type),
      reason: SafetyGuard.getReason(command) ?? SafetyGuard.getTip(level),
      rollbackCommand: rollback,
      canRollback: rollback != null && rollback.trim().isNotEmpty,
      // 可逆性独立判定，不从 rollback 命令反推：有回滚命令 ≠ 能回到原样
      // （`systemctl restart` 有 `systemctl stop`，但那不等于还原）。
      reversibility: ReversibilityAssessor.forCommand(command),
    );
  }

  /// 工具调用的影响说明
  ///
  /// 工具没有 shell 命令原文：把 `local_file_delete\n  path: x` 交给 [explain]
  /// 会按 shell 语义猜类型，落到 other 分支说出"修改服务器状态" —— 而 `local_*`
  /// 改的是跑 App 的这台机器。确认框说错影响对象，等于让用户在错误前提下点批准。
  ///
  /// 影响与还原两句成对维护：只读工具说"无需回滚"、有台账的说"可还原"、
  /// 没备份的（sftp/file_sync）必须承认"不自动备份"——多报安全性比不报更糟。
  ///
  /// [caps] / [command] 由调用方（引擎、确认卡）传入：能力矩阵是工具类自己
  /// 声明的，这里拿不到工具实例，也不该按名字再猜一遍（那会变成两份真源）。
  static RiskExplanation explainTool(String toolName,
      {ToolCapabilities? caps, String? command}) {
    final verdict = caps == null
        ? null
        : ReversibilityAssessor.forTool(caps, command: command);
    final entry = _toolImpacts[toolName];
    if (entry == null) {
      // 兜底不给"服务器/本机"结论：说错机器比说得不具体更危险
      return RiskExplanation(
        impact: UiText.t('执行工具调用，可能改动当前会话之外的状态',
            'Runs a tool call; may change state outside the current session'),
        canRollback: false,
        reversibility: verdict,
      );
    }
    final isZh = UiText.zh;
    return RiskExplanation(
      impact: entry.impactFor(isZh),
      canRollback: false,
      restoreHint: entry.restoreHintFor(isZh),
      reversibility: verdict,
    );
  }

  /// 台账记录的影响说明。
  ///
  /// 与 [explain] / [explainTool] 共用同一份文案与可逆性判定，展示层只渲染
  /// 不复制文案。分支规则（design §4.4）：
  /// - `source` 是文件工具名（非 shell / runbook / batch）→ [explainTool]，
  ///   影响文案来自工具体系，可逆性由能力矩阵判定（[caps] 由调用方从注册表取；
  ///   取不到传 null，只是隐藏可逆性等级，不影响其他内容）；
  /// - 其余（shell / runbook / batch / 旧记录 source 为 null）→ [explain]，
  ///   按命令文本推断。
  ///
  /// 旧记录中 `source == null && type == fileOperation` 的展示降级（不显示
  /// "按命令推断"的增强解释）由页面依据 [ChangeRecord.isLegacyFileToolRecord]
  /// 处理 —— 判定事实留在记录上，推理留在解释层，展示层只决定怎么降级。
  static RiskExplanation explainRecord(
    ChangeRecord record, {
    ToolCapabilities? caps,
  }) {
    final source = record.source;
    if (ChangeRecordSource.isToolSource(source)) {
      return explainTool(source!, caps: caps, command: null);
    }
    return explain(record.command);
  }

  static String _impactFor(ChangeType type) {
    switch (type) {
      case ChangeType.install:
        return UiText.t('安装或升级软件包，可能改变系统依赖，影响已有服务',
            'Installs or upgrades packages; may change system dependencies and affect running services');
      case ChangeType.uninstall:
        return UiText.t('卸载软件，依赖它的服务可能不可用',
            'Uninstalls software; services that depend on it may become unavailable');
      case ChangeType.startService:
        return UiText.t('启动服务，会改变当前运行状态',
            'Starts a service; changes the current running state');
      case ChangeType.stopService:
        return UiText.t('停止服务，依赖它的网站/接口会中断',
            'Stops a service; websites/APIs depending on it will go down');
      case ChangeType.restartService:
        return UiText.t('重启服务，网站/接口可能短暂中断',
            'Restarts a service; websites/APIs may blip briefly');
      case ChangeType.fileOperation:
        return UiText.t('修改、移动或删除文件，可能影响配置或数据',
            'Modifies, moves or deletes files; may affect configuration or data');
      case ChangeType.permission:
        return UiText.t('修改文件权限或属主，可能影响服务访问',
            'Changes file permissions or ownership; may affect service access');
      case ChangeType.modifyConfig:
        return UiText.t('修改配置文件，可能改变服务行为',
            'Modifies a configuration file; may change service behavior');
      case ChangeType.other:
        return UiText.t('修改服务器状态，请确认影响范围',
            'Changes server state — confirm the blast radius');
    }
  }
}

/// 工具影响文案：影响范围 + 还原方式（null 表示沿用"无自动回滚"提示）
///
/// 中英双份 const 存表，按当前 UI 语言在读取点选择：
/// UiText.t 不是 const，不能包进 const 表；存双语、读取时选语言，
/// 用户运行时切换语言也不会停留在旧文案。
class _ToolImpact {
  const _ToolImpact(this.impact, this.impactEn,
      [this.restoreHint, this.restoreHintEn]);
  final String impact;
  final String impactEn;
  final String? restoreHint;
  final String? restoreHintEn;

  String impactFor(bool isZh) => isZh ? impact : impactEn;
  String? restoreHintFor(bool isZh) => isZh ? restoreHint : restoreHintEn;
}

const _restoreFromBackupEn =
    'Restore: the generated backup can be put back from the change log';
const _readOnlyRestoreEn = 'Restore: read-only, nothing to roll back';
const _noChangeRestoreEn = 'Restore: no changes, nothing to roll back';

const _readOnly = _ToolImpact('只读操作，不改动任何状态',
    'Read-only operation; changes nothing', '还原：只读操作无需回滚', _readOnlyRestoreEn);

const Map<String, _ToolImpact> _toolImpacts = {
  // 本机文件：路径已过 LocalFilePolicy 白名单，改动进变更台账
  'local_file_delete': _ToolImpact(
      '删除本机文件（默认移入回收区，不直接抹掉）',
      'Deletes a local file (moved to the trash by default, not erased)',
      '还原：移入回收区的文件可在改动记录放回原路径',
      'Restore: trashed files can be put back to their original path from the change log'),
  'local_file_write': _ToolImpact(
      '写入本机文件（默认覆盖前自动备份）',
      'Writes a local file (auto-backup before overwrite by default)',
      '还原：生成的备份可在改动记录放回原路径',
      _restoreFromBackupEn),
  'local_file_patch': _ToolImpact(
      '替换本机文件中的一段文本（默认覆盖前自动备份）',
      'Replaces a text block in a local file (auto-backup before overwrite by default)',
      '还原：生成的备份可在改动记录放回原路径',
      _restoreFromBackupEn),
  'local_file_move': _ToolImpact(
      '移动或重命名本机文件',
      'Moves or renames a local file',
      '还原：可在改动记录放回原路径，被占用的目标保留为 .displaced 副本',
      'Restore: can be put back from the change log; an occupied target is kept as a .displaced copy'),
  'local_file_read': _readOnly,
  'local_dir_list': _readOnly,
  'local_file_search': _readOnly,
  'project_analyze': _readOnly,
  'cert_check': _readOnly,
  'multi_grep': _readOnly,
  'diff_files': _readOnly,
  'verify': _ToolImpact(
      '在主机上执行结构化验证（服务/端口/HTTP/配置/日志/进程/磁盘），只读检查，不改动状态',
      'Runs read-only verification checks on the host (service/port/HTTP/config/log/process/disk); changes nothing',
      '还原：只读操作无需回滚',
      _readOnlyRestoreEn),
  'host_profile': _ToolImpact(
      '采集并缓存主机的系统/服务/端口/计划任务/证书/包信息，只读采集，不改动状态',
      'Collects and caches OS/services/ports/cron/certificates/packages of the host; read-only, changes nothing',
      '还原：只读操作无需回滚',
      _readOnlyRestoreEn),
  'host_diff': _ToolImpact(
      '对比主机当前画像与上一版基线，只读查询，不改动主机',
      'Compares the current host profile with the previous baseline; read-only',
      '还原：只读操作无需回滚',
      _readOnlyRestoreEn),
  'change_history': _ToolImpact(
      '查询主机的变更台账与最近改动，只读查询，不改动主机',
      'Reads the change history of the host; read-only',
      '还原：只读操作无需回滚',
      _readOnlyRestoreEn),

  // 主机记忆：写入的是本机记忆库（会进后续会话的提示词），不碰目标主机
  'memory_recall': _readOnly,
  'memory_remember': _ToolImpact(
      '把一条事实写入本机的主机记忆库，后续会话会把它注入提示词；不改动任何服务器',
      'Writes a fact into this machine\'s host-memory store; later sessions inject it into the prompt — nothing on any server changes',
      '还原：记忆可在记忆面板删除或淡忘，淡忘后 90 天内可恢复',
      'Restore: memories can be deleted or forgotten in the memory panel; forgotten ones are restorable within 90 days'),
  'memory_forget': _ToolImpact(
      '淡忘（软删除）一条主机记忆：不再注入提示词，但记录仍在，可在记忆面板恢复',
      'Forgets (soft-deletes) a host memory: no longer injected, but the record remains and can be restored in the panel',
      '还原：软删除不抹数据，可在记忆面板恢复该条记忆',
      'Restore: soft delete keeps the record; it can be restored in the memory panel'),

  // 连接草案 / 工作流：草案只落本机库；执行类才动主机
  'host_draft': _ToolImpact(
      '起草一条服务器连接草案（只写本机草案表，不含任何凭据），不会真正创建连接，也不会连接该服务器',
      'Drafts a server connection (local draft table only, no credentials); does not create the connection or contact that server',
      '还原：草案可在连接草案面板丢弃；确认前不会进入主机列表',
      'Restore: the draft can be discarded in the drafts panel; it stays out of the host list until accepted'),
  'host_inventory': _readOnly,
  'runbook_list': _readOnly,
  'runbook_propose': _ToolImpact(
      '生成一条工作流草案（只写本机草案表），用户确认前不会进入模板库，也不会执行任何命令',
      'Drafts a runbook (local draft table only); nothing enters the template library and no command runs before the user confirms',
      '还原：草案可在工作流草案面板丢弃',
      'Restore: the draft can be discarded in the runbook-drafts panel'),
  'runbook_run': _ToolImpact(
      '在当前会话主机上执行已保存的工作流模板命令，可能改变该主机状态',
      'Runs a saved runbook command on the current session host; may change that host\'s state',
      '还原：工作流没有内置自动回滚；执行过的命令会记入审计与改动台账，但多数模板无法自动生成回滚命令',
      'Restore: runbooks have no built-in rollback; the command is recorded in the audit log and change ledger, but most templates have no auto-generated rollback'),
  'runbook_schedule': _ToolImpact(
      '新建或启停定时工作流：计划会在无人值守时自动执行，可能改变主机状态',
      'Creates or toggles a scheduled runbook; it runs unattended and may change host state',
      '还原：停用计划只能阻止后续执行，已产生的副作用不会撤销',
      'Restore: disabling the schedule stops future runs but does not undo past effects'),
  'audit_query': _readOnly,

  // 托管后台作业：命令本身可能改变主机状态，且作业独立于任务运行
  'job_start': _ToolImpact(
      '在主机上启动脱离会话的后台作业并立即返回：作业会继续运行，可能改变主机状态',
      'Starts a detached background job on the host and returns immediately; the job keeps running and may change host state',
      '还原：后台作业没有自动回滚；可用 job_cancel 终止，已产生的部分结果不会撤销',
      'Restore: background jobs have no automatic rollback; use job_cancel to stop them, partial results are not undone'),
  'job_status': _readOnly,
  'job_logs': _readOnly,
  'job_list': _readOnly,
  'job_cancel': _ToolImpact(
      '终止后台作业及其子进程，已写出的部分结果不会回滚',
      'Terminates the background job and its child processes; partial results are not rolled back',
      '还原：取消不可逆，需要恢复请重新执行原作业',
      'Restore: cancellation is irreversible; re-run the original job if needed'),

  // 多机发布：批次日 + 健康门；失败可选按主机回滚
  'rollout_plan': _ToolImpact(
      '生成多机发布计划（批次/健康门/失败策略/漂移检查），只读，不改动任何主机',
      'Builds a multi-host rollout plan (batches/health gate/failure policy/drift check); read-only',
      '还原：只读操作无需回滚',
      _readOnlyRestoreEn),
  'rollout_execute': _ToolImpact(
      '按批次在多台主机上执行发布命令，可能同时改变多台主机的服务状态',
      'Runs the rollout command across hosts in batches; may change services on multiple hosts',
      '还原：每台执行前会采集任务级快照；rollbackOnFailure=true 时中止会按主机逆序回滚',
      'Restore: a task-level snapshot is captured before each host; with rollbackOnFailure=true an abort rolls back per host in reverse order'),

  // 远程文件：file_write/file_patch 会备份，传输类不会
  'file_write': _ToolImpact(
      '写入服务器上的文件（默认覆盖前自动备份）',
      'Writes a file on the server (auto-backup before overwrite by default)',
      '还原：生成的备份可在改动记录放回原路径',
      _restoreFromBackupEn),
  'file_patch': _ToolImpact(
      '替换服务器文件中的一段文本（默认覆盖前自动备份）',
      'Replaces a text block in a server file (auto-backup before overwrite by default)',
      '还原：生成的备份可在改动记录放回原路径',
      _restoreFromBackupEn),
  'sftp_upload': _ToolImpact('上传本机文件到服务器，同名远程文件会被覆盖且不备份',
      'Uploads a local file to the server; a same-named remote file is overwritten without backup'),
  'upload_to': _ToolImpact('上传本机文件到指定主机，同名远程文件会被覆盖且不备份',
      'Uploads a local file to the selected host; a same-named remote file is overwritten without backup'),
  'broadcast_upload': _ToolImpact('向多台主机广播上传，各主机的同名文件都会被覆盖且不备份',
      'Broadcast-uploads to multiple hosts; same-named files on every host are overwritten without backup'),
  'sftp_download': _ToolImpact('下载远程文件到本机，同名本地文件会被覆盖且不备份',
      'Downloads a remote file to this machine; a same-named local file is overwritten without backup'),
  'sftp_file_read': _readOnly,
  'collect_file': _ToolImpact('从多台主机采集文件到本机目录，不改动远程状态',
      'Collects files from multiple hosts into a local directory; remote state is unchanged'),
  'file_sync': _ToolImpact('开启本地与远程目录的持续同步：本地改动会自动推送到远端',
      'Turns on continuous sync between a local and a remote directory: local edits are pushed to the remote automatically'),

  // 远程执行 / 本机构建 / 公网
  'exec_on': _ToolImpact('在远程主机上执行命令，可能改变该主机状态',
      'Runs a command on the remote host; may change that host\'s state'),
  'exec_batch': _ToolImpact('在多台主机上执行同一条命令，可能改变这些主机状态',
      'Runs the same command on multiple hosts; may change their state'),
  'check_connectivity': _ToolImpact(
      '探测各主机的连通性，不改动主机状态',
      'Probes connectivity of each host; changes nothing on them',
      '还原：只读操作无需回滚',
      _readOnlyRestoreEn),
  'build_project': _ToolImpact('在本机执行构建命令，会写入项目的产物目录',
      'Runs the build on this machine; writes into the project output directory'),
  'package_project': _ToolImpact('在本机打包构建产物，会写出压缩包文件',
      'Packages build artifacts on this machine; writes archive files'),
  'local_exec': _ToolImpact(
      '在运行 App 的本机执行命令，可能修改本机文件、Docker 或系统服务',
      'Runs a command on the machine hosting this app; may modify local files, Docker or system services',
      '还原：本机 shell 无自动回滚，请以确认卡片中的命令与 cwd 为准',
      'Restore: the local shell has no automatic rollback — rely on the command and cwd shown in the confirmation card'),
  'web_search': _ToolImpact(
      '访问公网检索，不改动任何主机状态',
      'Searches the public web; changes nothing on any host',
      '还原：不涉及改动无需回滚',
      _noChangeRestoreEn),
  'fetch_url': _ToolImpact(
      '访问公网拉取内容，不改动任何主机状态',
      'Fetches content from the public web; changes nothing on any host',
      '还原：不涉及改动无需回滚',
      _noChangeRestoreEn),
  // 密码只写进本机加密凭据库，不改动服务器；但用户要知道自己正在交出特权凭据
  'provide_password': _ToolImpact(
      '请用户输入特权（sudo）密码，保存到本机加密凭据库；不改动服务器上的任何状态',
      'Asks the user for the privileged (sudo) password and stores it in this machine\'s encrypted credential vault; nothing on the server changes',
      '还原：可在主机设置里清除已保存的 sudo 密码',
      'Restore: the saved sudo password can be cleared in host settings'),
};
