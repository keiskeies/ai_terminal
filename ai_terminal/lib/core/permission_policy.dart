import '../models/agent_permission_mode.dart';
import '../services/tool_capabilities.dart';
import 'safety_guard.dart';

/// 引擎对一条命令的最终处置。
enum CommandGateDecision {
  execute,
  confirm,
  reject,
}

/// 写入 `AgentEvent.permissionDecision` 的稳定字符串。
///
/// 事件会落盘并在历史里回放，不能用随枚举改名的裸值。
const String kPermissionDecisionExecute = 'execute';
const String kPermissionDecisionConfirm = 'confirm';
const String kPermissionDecisionReject = 'reject';

/// 按当前权限档位决定一条命令该怎么处理。
///
/// 这是引擎门控与 UI 事件快照共用的唯一实现，避免两边各写一份矩阵后漂移。
CommandGateDecision decideCommand(
  SafetyLevel level,
  AgentPermissionMode mode,
) {
  if (mode == AgentPermissionMode.readOnly) {
    return level == SafetyLevel.safe
        ? CommandGateDecision.execute
        : CommandGateDecision.reject;
  }
  if (level == SafetyLevel.blocked) {
    return mode == AgentPermissionMode.fullAuto
        ? CommandGateDecision.execute
        : CommandGateDecision.confirm;
  }
  if (level == SafetyLevel.warn) {
    return mode == AgentPermissionMode.ask
        ? CommandGateDecision.confirm
        : CommandGateDecision.execute;
  }
  return CommandGateDecision.execute;
}

/// 破坏性工具（local_file_delete 等）是否需要用户确认。
///
/// 只读模式下工具在更早的"工具自身是否只读"门控就被拒绝，
/// 这里只区分"全自动放行"与"其余档位先问"。
///
/// **已废弃**：新代码请用 [toolNeedsConfirm]，它同时考虑可逆性。
/// 保留仅为兼容仍按下标判断的旧调用点。
bool destructiveToolNeedsConfirm(AgentPermissionMode mode) =>
    mode != AgentPermissionMode.fullAuto;

/// 工具调用是否需要用户确认（优化方案 §5.3）。
///
/// 与旧判据的本质差别在 `auto` 档：
///
/// ```
/// 旧：mode != fullAuto          → auto 档只要不是破坏性就不问
/// 新：reversibility != full     → auto 档只对"能完整回滚"的操作不问
/// ```
///
/// `auto` 的语义应该是"能自动就自动"，而自动的前提是**出错了能退**。
/// 有完整备份的 `file_write` 可以静默执行；覆盖且不备份的 `sftp_upload`、
/// 一次打 N 台的 `exec_batch` 不行 —— 用户按下 auto 时心里想的就是这个。
///
/// 只读档返回 true 只是形式上的：非只读工具在 ToolGate 已被拒绝，
/// 走不到确认这一步。
bool toolNeedsConfirm(ToolCapabilities caps, AgentPermissionMode mode) {
  if (!caps.requiresConfirm) return false;
  return switch (mode) {
    AgentPermissionMode.readOnly => true,
    AgentPermissionMode.ask => true,
    AgentPermissionMode.auto => caps.reversibility != Reversibility.full,
    AgentPermissionMode.fullAuto => false,
  };
}
