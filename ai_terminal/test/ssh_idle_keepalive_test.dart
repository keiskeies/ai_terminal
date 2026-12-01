import 'package:flutter_test/flutter_test.dart';

import 'package:ai_terminal/models/host_config.dart';
import 'package:ai_terminal/services/ssh_service.dart';
import 'package:ai_terminal/utils/command_markers.dart';

/// 空闲链路保活（连接级，不依赖命令在途）。
///
/// 覆盖的正是"服务器按时到点自己断，软件完全不知道"这条路径：命令级看门狗
/// 只在命令执行期间探活，两条命令之间的空窗里链路死了没人发现；服务器按空闲
/// 时长回收会话还往往是静默消失（没有 FIN），`onDone` 也不触发。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() => CommandMarkers.nonceForTesting = '');
  tearDownAll(() => CommandMarkers.nonceForTesting = null);

  late SSHService ssh;
  late int probes;
  late int dropNotifications;

  SSHService buildService() => SSHService(HostConfig.create(
        id: 'idle-1',
        name: 'idle-host',
        host: '127.0.0.1',
        username: 'tester',
        authType: 'password',
      ))
        ..isConnectedForTesting = true
        ..confirmAliveForTesting();

  setUp(() {
    ssh = buildService();
    probes = 0;
    dropNotifications = 0;
    ssh.onDisconnected = () => dropNotifications++;
  });

  tearDown(() {
    ssh.dispose();
  });

  void probeDead() {
    ssh.livenessProbeForTesting = () async {
      probes++;
      throw StateError('ping 无响应');
    };
  }

  void probeAlive() {
    ssh.livenessProbeForTesting = () async {
      probes++;
    };
  }

  test('空闲期间连续探测失败 → 判定断连并通知上层', () async {
    probeDead();
    // 空窗里链路死掉：把上次确认时刻推到阈值之前，模拟"已经闲了一阵"
    ssh.expireAliveConfirmationForTesting();

    await ssh.probeWhenIdleForTesting();
    expect(ssh.isConnected, isTrue, reason: '单次失败可能只是抖动，先别拆');
    expect(dropNotifications, 0);

    await ssh.probeWhenIdleForTesting();
    expect(ssh.isConnected, isFalse, reason: '连续两次无应答即为肯定证据');
    expect(dropNotifications, 1,
        reason: '必须走 onDisconnected，否则 tab 不出 lost 角标、不排自动重连');
    expect(probes, 2);
  });

  test('探测成功只刷新活性时刻，不打扰用户', () async {
    probeAlive();
    ssh.expireAliveConfirmationForTesting();

    await ssh.probeWhenIdleForTesting();

    expect(ssh.isConnected, isTrue);
    expect(dropNotifications, 0);
    expect(probes, 1);

    // 刚确认过活 → 下一轮轮询直接短路，不再白付 RTT
    await ssh.probeWhenIdleForTesting();
    expect(probes, 1, reason: '链路活着时按周期付费，不该每轮都探');
  });

  test('刚刚确认过活时空闲轮询不发探测', () async {
    probeAlive();
    // confirmAliveForTesting() 已在 setUp 调用，此刻链路是"新鲜确认"状态

    await ssh.probeWhenIdleForTesting();

    expect(probes, 0, reason: '命令连发/刚建连时零额外 RTT');
  });

  test('无探测能力时绝不判死（没 client ≠ 断连）', () async {
    // 不注入探针、也没有真实 SSHClient
    ssh.expireAliveConfirmationForTesting();

    await ssh.probeWhenIdleForTesting();
    await ssh.probeWhenIdleForTesting();

    expect(ssh.isConnected, isTrue, reason: '探测不了不能当成"已断连"');
    expect(dropNotifications, 0);
  });

  test('命令在途时让位给命令级看门狗，不叠探测', () async {
    probeAlive();
    ssh.silenceLimitForTesting = const Duration(seconds: 30);

    // 不先把活性时刻推老：否则开工前的活性预检会先探一次，污染计数
    final pending =
        ssh.executeAndWait('long running', timeout: const Duration(seconds: 30));
    await Future<void>.delayed(const Duration(milliseconds: 200));

    ssh.expireAliveConfirmationForTesting();
    await ssh.probeWhenIdleForTesting();
    expect(probes, 0, reason: '执行锁被占着 → 那条命令自己有看门狗');

    ssh.outputController.add('EXITCODE_1:0\r\n');
    final result = await pending;
    expect(result.exitCode, 0);

    // 命令收尾后恢复空闲探测能力
    ssh.expireAliveConfirmationForTesting();
    await ssh.probeWhenIdleForTesting();
    expect(probes, greaterThan(0));
  });

  test('断开后空闲轮询不再发探测', () async {
    probeDead();
    ssh.expireAliveConfirmationForTesting();
    await ssh.probeWhenIdleForTesting();
    await ssh.probeWhenIdleForTesting();
    expect(ssh.isConnected, isFalse);
    final probesAtDrop = probes;

    await ssh.probeWhenIdleForTesting();

    expect(probes, probesAtDrop, reason: '已断开的连接没有探测对象');
    expect(dropNotifications, 1, reason: '掉线通知只发一次');
  });
}
