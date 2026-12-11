import 'command_executor.dart';
import 'ssh_service.dart';

/// 当前执行器绑定的主机 id；本机执行统一返回 [localHostId]。
///
/// 单独一处定义的原因：返回值会被写进 host_memories.hostId、变更台账与审计
/// 元数据里。四处各写一份 `'local'` 字面量时，任何一处改动都会让同一台"本机"
/// 在记忆表里变成两个不同主机，注入与级联删除随之错位。
String executorHostId(CommandExecutor executor) {
  if (executor is SSHService) return executor.config.id;
  return localHostId;
}

/// 本机执行器使用的固定主机 id 哨兵。
///
/// 不是主机表里的真实 id（主机表 id 是 UUID），因此按 hostId 级联删除永远
/// 不会误删本机记忆；记忆面板把它显示为"本机"。
const String localHostId = 'local';
