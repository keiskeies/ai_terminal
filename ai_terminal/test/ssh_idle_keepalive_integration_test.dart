import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:ai_terminal/core/security/ssh_client_security.dart';
import 'package:ai_terminal/core/security/ssh_host_key_policy.dart';
import 'package:ai_terminal/core/security/ssh_host_key_store.dart';
import 'package:ai_terminal/core/security/ssh_host_key_verifier.dart';
import 'package:ai_terminal/models/host_config.dart';
import 'package:ai_terminal/services/command_executor.dart';
import 'package:ai_terminal/services/ssh_service.dart';

/// 空闲保活的真实链路集成测试。
///
/// 与 ssh_idle_keepalive_test.dart（用 livenessProbeForTesting 替换传输层
/// 探测）互补：这里跑真 TCP + 真 SSH 握手 + 真 `keepalive@openssh.com`
/// global request，判定完全由链路本身决定，没有缝隙可注入。
///
/// 夹具由本文件自己拉起、自己收回（test/fixtures/*.py），端口一律由内核分配，
/// 因此不依赖外部脚本、也不会和机器上已占用的端口打架。缺少 python 或
/// paramiko 时整组跳过——CI 就是这种情况。
/// 横幅按显示宽度（wcwidth）对齐，不是 String.length：框线行全是单宽字符，
/// 两者相等，这里只取长度做收窄断言。
int firstLength(String s) => s.length;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final available = _fixturePython();

  if (available == null) {
    // 显式留一条跳过用例，避免"整组没注册"被误读成已验证通过。
    test('真实链路夹具未就绪', () {},
        skip: '需要 python3 + paramiko 才能跑真实 SSH 夹具');
    return;
  }

  group('真实链路（本地 SSH 夹具 + 黑洞代理）', () {
    late _FixtureSet fixture;

    setUpAll(() async {
      fixture = await _FixtureSet.start(available);
      // 夹具用的是自签主机密钥：主机身份确认走 store + 交互弹窗，测试进程里
      // 没有 UI，必须整体替换成"直接放行"。
      SshClientSecurity.verifierOverride = _AlwaysTrustVerifier();
    });

    tearDownAll(() async {
      SshClientSecurity.verifierOverride = null;
      await fixture.stop();
    });

    late SSHService ssh;
    late int dropCount;

    Future<void> connect() async {
      ssh = SSHService(HostConfig.create(
        id: 'it1',
        name: 'fixture',
        host: '127.0.0.1',
        port: fixture.dataPort,
        username: 'tester',
        authType: 'password',
      ));
      dropCount = 0;
      ssh.onDisconnected = () => dropCount++;
      await ssh.connect(password: 'pw').timeout(const Duration(seconds: 20));
    }

    tearDown(() async {
      try {
        await fixture.ctrl('resume');
      } catch (_) {}
      ssh.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });

    // 登录横幅走真链路。夹具的 PTY 会把初始化串里的 printf 渲染成真正的清屏
    // 序列，因此这里能钉住最要紧的那条顺序：横幅必须排在清屏之后，否则会被
    // 自己刚发出的初始化串抹掉（用户看到的就是"连上又什么都没有了"）。
    test('建连输出里带登录横幅，且排在初始化清屏之后', () async {
      ssh = SSHService(HostConfig.create(
        id: 'it-banner',
        name: 'fixture',
        host: '127.0.0.1',
        port: fixture.dataPort,
        username: 'tester',
        authType: 'password',
      ));
      final out = StringBuffer();
      // 必须早于 connect 订阅：横幅就在 connect 末尾写进输出流
      final sub = ssh.output.listen(out.write);
      try {
        await ssh
            .connect(password: 'pw', columns: 70)
            .timeout(const Duration(seconds: 20));
        await Future<void>.delayed(const Duration(milliseconds: 200));
      } finally {
        await sub.cancel();
      }

      final text = out.toString();
      expect(text, contains('SSH session to tester@127.0.0.1'));
      expect(text, contains('X11-forwarding'),
          reason: 'dartssh2 从未申请 X11 转发，这行必须给 ✗');
      expect(text, contains('\r\n\$ '), reason: '横幅之后仍要交回提示符');
      // 按 columns=70 收窄，不能按默认 80 列撑破窄终端
      final topRule = RegExp('┌[─]*┐').firstMatch(text);
      expect(topRule, isNotNull, reason: '框线缺失 = 横幅没打出来');
      expect(topRule!.group(0)!.length, 70);
      // 顺序断言：横幅抢在清屏之前的话，框线会被自己刚发的初始化串抹掉
      final clear = text.indexOf('\x1b[2J');
      expect(clear, greaterThanOrEqualTo(0), reason: '夹具应回传真清屏序列');
      expect(clear, lessThan(text.indexOf('┌')),
          reason: '横幅必须落在清屏之后，否则用户看不到');
    });

    // 另一条分支：等不到清屏（老 shell、初始化串被 banner 拦掉、或远端把清屏吃
    // 了）时，1.2 s 超时后照常打横幅——建连不能卡在这一步。
    test('等不到清屏也照常打出横幅，不拖住建连', () async {
      ssh = SSHService(HostConfig.create(
        id: 'it-banner-noclear',
        name: 'fixture',
        host: '127.0.0.1',
        port: fixture.dataPort,
        username: 'tester-noclear',
        authType: 'password',
      ));
      final out = StringBuffer();
      final sub = ssh.output.listen(out.write);
      try {
        await ssh
            .connect(password: 'pw', columns: 70)
            .timeout(const Duration(seconds: 20));
        await Future<void>.delayed(const Duration(milliseconds: 200));
      } finally {
        await sub.cancel();
      }

      final text = out.toString();
      expect(text, isNot(contains('\x1b[2J')), reason: '前置条件：没有清屏回传');
      expect(text, contains('SSH session to tester-noclear@127.0.0.1'),
          reason: '等不到清屏也要落横幅');
      expect(text, contains('\r\n\$ '));
    });

    test('链路健康时命令正常完成，空闲探测不误伤', () async {
      await connect();
      expect(ssh.isConnected, isTrue);

      final r = await ssh
          .executeAndWait('uname -a', timeout: const Duration(seconds: 15));
      expect(r.exitCode, 0);
      expect(r.stdout, contains('Linux'));
      expect(dropCount, 0, reason: '健康链路绝不能被空闲探测判死');

      // 连续几个空闲周期：探测必须成功，连接保持
      for (var i = 0; i < 3; i++) {
        await ssh.probeWhenIdleForTesting();
      }
      expect(ssh.isConnected, isTrue);
      expect(dropCount, 0);
    });

    test('链路黑洞化后空闲探测判定断开并通知上层', () async {
      await connect();
      final first = await ssh
          .executeAndWait('uname -a', timeout: const Duration(seconds: 15));
      expect(first.exitCode, 0);

      await fixture.ctrl('blackhole');
      // 黑洞后链路已不可信：让"刚确认存活"的窗口过期，模拟服务器在两次命令
      // 之间把连接悄悄掐掉（用户报的正是这种空闲掉线）。
      ssh.expireAliveConfirmationForTesting();

      await ssh.probeWhenIdleForTesting();
      expect(ssh.isConnected, isTrue, reason: '单次无响应按抖动处理，不判死');
      expect(dropCount, 0);

      await ssh.probeWhenIdleForTesting();
      expect(ssh.isConnected, isFalse, reason: '连续两次无响应即判定断开');
      expect(dropCount, 1, reason: '必须通知上层，否则 tab 仍显示已连接');
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('黑洞期间命令以 disconnected 收尾，不再伪装成超时', () async {
      await connect();
      await fixture.ctrl('blackhole');
      ssh.expireAliveConfirmationForTesting();

      final r = await ssh
          .executeAndWait('uname -a', timeout: const Duration(seconds: 30))
          .timeout(const Duration(seconds: 25));
      expect(r.failureKind, CommandFailureKind.disconnected);
      expect(r.timedOut, isFalse);
    }, timeout: const Timeout(Duration(minutes: 2)));
  });
}

/// 同步预检：找一个能 `import paramiko` 的解释器，找不到返回 null。
///
/// 必须在注册用例前同步得出——`skip` 在 `group()` 调用时就被读取，放到
/// setUpAll 里再判定已经太晚，只会得到"假通过"。
String? _fixturePython() {
  for (final exe in ['python3', 'python']) {
    try {
      final r = Process.runSync(exe, ['-c', 'import paramiko']);
      if (r.exitCode == 0) return exe;
    } on ProcessException {
      // 该解释器不存在，试下一个
    }
  }
  return null;
}

/// 一对子进程：假 SSH 服务器 + 黑洞代理，端口由内核分配后回读。
class _FixtureSet {
  _FixtureSet(this._server, this._proxy, this.dataPort, this._ctrlPort);

  final Process _server;
  final Process _proxy;
  final int dataPort;
  final int _ctrlPort;

  static const _bootTimeout = Duration(seconds: 45);

  static Future<_FixtureSet> start(String python) async {
    final serverScript = _fixturePath('fake_ssh_server.py');
    final proxyScript = _fixturePath('blackhole_proxy.py');

    final server = await _spawn(python, [serverScript, '--port', '0']);
    try {
      final serverPort = await _awaitPort(
          server, 'SSH_TEST_SERVER_READY', 'fake_ssh_server.py');
      final proxy = await _spawn(python,
          [proxyScript, '--upstream-host', '127.0.0.1', '--upstream-port', '$serverPort']);
      try {
        final ports = await _awaitPorts(
            proxy, 'PROXY_READY', 'blackhole_proxy.py', 2);
        return _FixtureSet(server, proxy, ports[0], ports[1]);
      } catch (_) {
        proxy.kill(ProcessSignal.sigterm);
        rethrow;
      }
    } catch (_) {
      server.kill(ProcessSignal.sigterm);
      rethrow;
    }
  }

  static String _fixturePath(String name) {
    for (final base in ['test/fixtures', 'fixtures']) {
      final p = File('$base/$name');
      if (p.existsSync()) return p.absolute.path;
    }
    throw StateError('找不到夹具 $name（相对 ${Directory.current.path}）');
  }

  static Future<Process> _spawn(String exe, List<String> args) =>
      Process.start(exe, args);

  static Future<List<int>> _awaitPorts(
      Process proc, String tag, String label, int count) async {
    final err = StringBuffer();
    unawaited(proc.stderr
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .forEach(err.writeln)
        .catchError((_) {}));
    final ready = proc.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .firstWhere((l) => l.startsWith(tag), orElse: () => '');
    try {
      final line = await ready.timeout(_bootTimeout);
      final parts = line.split(RegExp(r'\s+'));
      if (parts.length < 1 + count) {
        throw StateError('$label 就绪行缺少端口：$line，stderr:\n$err');
      }
      return parts.skip(1).take(count).map(int.parse).toList();
    } on TimeoutException {
      throw StateError(
          '$label 未在 ${_bootTimeout.inSeconds}s 内就绪，stderr:\n$err');
    }
  }

  static Future<int> _awaitPort(
          Process proc, String tag, String label) async =>
      (await _awaitPorts(proc, tag, label, 1)).single;

  Future<void> ctrl(String cmd) async {
    final s = await Socket.connect(InternetAddress.loopbackIPv4, _ctrlPort,
        timeout: const Duration(seconds: 2));
    s.add(utf8.encode(cmd));
    await s.flush();
    await s.first.timeout(const Duration(seconds: 2));
    s.destroy();
  }

  Future<void> stop() async {
    try {
      await ctrl('quit');
    } catch (_) {
      _proxy.kill(ProcessSignal.sigterm);
    }
    _server.kill(ProcessSignal.sigterm);
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}

/// 集成测试专用：本地夹具的自签密钥直接放行。
class _AlwaysTrustVerifier extends SshHostKeyVerifier {
  _AlwaysTrustVerifier() : super(store: SshHostKeyStore());

  @override
  Future<bool> verify({
    required String alias,
    required String routeKey,
    required String routeLabel,
    required String keyType,
    required String fingerprint,
    required bool isJumpHost,
  }) async {
    SshHostKeyPolicy.validateKeyType(keyType);
    return true;
  }
}
