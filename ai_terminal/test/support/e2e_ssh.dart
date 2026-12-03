import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:ai_terminal/core/security/ssh_client_security.dart';
import 'package:ai_terminal/core/security/ssh_host_key_store.dart';
import 'package:ai_terminal/core/security/ssh_host_key_verifier.dart';
import 'package:ai_terminal/services/ssh_service.dart';

Database? _keyDb;

/// 真机 E2E 的主机密钥信任装配。
///
/// 应用在真机链路上走真实 verifier + 持久信任库；测试环境没有 DbInit/Main 的
/// 装配，若沿用默认 verifier 会因信任库不可用而在认证前拒连。这里改为
/// 内存信任库 + TOFU 自动接受，验证的仍是真实的主机密钥校验链路。
Future<void> setUpE2EHostKeyTrust() async {
  sqfliteFfiInit();
  final db = await databaseFactoryFfi.openDatabase(
    inMemoryDatabasePath,
    options: OpenDatabaseOptions(singleInstance: false),
  );
  await db.execute(sshHostKeysCreateSql);
  _keyDb = db;
  SshClientSecurity.verifierOverride =
      SshHostKeyVerifier(store: SshHostKeyStore(databaseOverride: db));
  SshHostKeyPromptService.setHandler(
      (req) async => const SshHostKeyPromptResponse.accept());
}

Future<void> tearDownE2EHostKeyTrust() async {
  SshClientSecurity.verifierOverride = null;
  SshHostKeyPromptService.setHandler(null);
  await _keyDb?.close();
  _keyDb = null;
}

/// E2E 用例共用的 SSH 连接。
///
/// 连接失败时必须翻成"凭据或网络问题"。原先直接把 dartssh2 的异常抛出去，
/// 密码打错时输出是一坨 `ssh_transport.dart` 堆栈 + `Some tests failed`，
/// 看起来跟被测代码坏了没有区别 —— 而这些用例默认 skip，能跑到这一步说明
/// 是有人主动按文档来验真机的，误导他一次就浪费一轮。
///
/// 密码不进消息：失败原因里带上它就等于写进测试日志。
Future<void> connectE2ESsh(
  SSHService ssh, {
  required String password,
  required String user,
  required String host,
  required int port,
}) async {
  try {
    await ssh.connect(password: password);
  } catch (e) {
    throw StateError(
      'SSH 连接失败（$user@$host:$port）：这是凭据或网络问题，不是被测代码的缺陷。\n'
      '请确认 E2E_SSH_PASSWORD 正确、目标容器在跑（docker ps）、端口映射没变。\n'
      '原始错误: $e',
    );
  }
}
