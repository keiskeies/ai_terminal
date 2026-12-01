
import 'package:flutter_test/flutter_test.dart';

import 'package:ai_terminal/core/security/ssh_client_security.dart';
import 'package:ai_terminal/models/host_config.dart';
import 'package:ai_terminal/services/ssh_service.dart';
import 'support/fake_debian_ssh_server.dart';

/// 建连期输出的送达回归测试。
///
/// 盯的是订阅时序，不是横幅内容（内容见 connection_banner_test.dart /
/// ssh_idle_keepalive_integration_test.dart）。那两个文件都在 connect() **之前**
/// 订阅 `ssh.output`，而生产路径是 `SSHConnectionPool.acquire()` 返回之后才订阅
/// （terminal_provider 的 `_openSsh`）。`outputController` 是 broadcast，没有监听
/// 者时 add() 直接丢弃，所以登录横幅与远端登录信息在这条差异里可以整段消失而测试
/// 全绿——真机就是这个现象：连上了，屏幕上一片空白。
///
/// 这里刻意把订阅放到 connect() 之后，复现生产顺序。夹具是 support 里的最小 paramiko
/// SSH 服务器：shell 一开就推一段 Debian 登录信息，用来覆盖"远端先于横幅推的东西"。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final python = findPythonWithParamiko();

  group('建连期输出必须送达 connect 之后才订阅的外部监听者', () {
    late FakeDebianSshServer server;

    setUpAll(() async {
      server = await FakeDebianSshServer.start(python!);
      SshClientSecurity.verifierOverride = AlwaysTrustSshHostVerifier();
    });

    tearDownAll(() async {
      SshClientSecurity.verifierOverride = null;
      await server.stop();
    });

    test('connect() 返回后才订阅，也要拿到横幅和远端登录信息，且不重复', () async {
      final ssh = SSHService(HostConfig.create(
        id: 'late-sub',
        name: 'fixture',
        host: '127.0.0.1',
        port: server.port,
        username: 'tester',
        authType: 'password',
      ));
      try {
        // 与生产一致：先建连，再订阅。这一步曾经把整段建连输出丢掉。
        await ssh
            .connect(password: 'pw', columns: 70)
            .timeout(const Duration(seconds: 25));

        final out = StringBuffer();
        final sub = ssh.output.listen(out.write);
        // 横幅与夹具登录信息都在 connect 返回前就写进了输出流，中间没有任何 await
        // 让别的回调插进来——所以这一刻它们必定全在补发缓存里。留一点余量只是为了
        // 让补发的投递跑完，不参与正确性判定。
        await Future<void>.delayed(const Duration(milliseconds: 300));
        await sub.cancel();

        final text = out.toString();
        expect(text, contains('SSH session to tester@127.0.0.1'),
            reason: '登录横幅丢了 = 建连期输出没接到监听者之前那一段');
        expect(text, contains('Last login: Mon Nov 30 11:28:15 2026 from 192.168.1.10'),
            reason: '远端在 shell 打开时就推的登录信息同样不能丢');
        expect(text, contains('\r\n\$ '), reason: '横幅之后仍要交回提示符');

        expect(_count(text, 'SSH session to tester@127.0.0.1'), 1,
            reason: '补发 + 实时转发不能把横幅打两遍');
        expect(_count(text, 'Linux i78750k 6.12.115+deb13.1-amd64'), 1,
            reason: '登录信息只出现一次 = 转发链没有重复订阅');

        // 顺序：横幅 → 远端登录信息 → 提示符（MobaXterm 的排法）。远端先推的登录信息
        // 不能排在横幅之前，否则它会被 init 末尾的清屏抹掉 = 屏幕上什么都看不见。
        final bottomRule = text.indexOf('└');
        final motdAt = text.indexOf('Linux i78750k 6.12.115+deb13.1-amd64');
        final promptAt = text.indexOf('\r\n\$ ');
        expect(bottomRule, greaterThan(-1));
        expect(motdAt, greaterThan(bottomRule),
            reason: '登录信息必须在横幅之后补发，否则会落在清屏里被抹掉');
        expect(motdAt, lessThan(promptAt),
            reason: '补发要在交回提示符之前完成，顺序不能倒');

        // 补发的块必须整块用 CRLF 连接：裸 \n 只下移不回到行首，第二行会接在上一
        // 行末尾，远端登录信息就变成一段阶梯状乱码（横幅踩过同一个坑）。
        expect(text, contains('free software;\r\nthe exact distribution terms'),
            reason: '远端用裸换行分隔的行，补发时要补齐成 CRLF');
        expect(text, contains('/usr/share/doc/*/copyright.\r\n\r\nDebian GNU/Linux comes'),
            reason: '真 motd 那个空行要原样留着，不能塌成一行');
        expect(text.contains('\r\r'), isFalse,
            reason: '远端那个悬挂回车要归一，否则补发结束时光标落点不可预测');

        final topRule = RegExp('┌[─]*┐').firstMatch(text);
        expect(topRule, isNotNull);
        expect(topRule!.group(0)!.length, 70,
            reason: '按 columns=70 收窄，不能按默认 80 列撑破窄终端');
        // 顶框必须落在第 0 列：清屏后 bash 又补了一个提示符（夹具是
        // `tester@fakebox:~$ `），光标停在它后面。少了那个 \r，顶框就跟着提示符
        // 右移，而框体内部照旧对齐——于是只有第一行是歪的。
        final topRuleAt = text.indexOf('┌');
        expect(text.substring(topRuleAt - 2, topRuleAt), '\r\n',
            reason: '横幅前必须回到行首，否则顶框跟着远端提示符右移');
        // 补发的登录信息首行同一条规矩：光标此刻停在框底最后一格那一列，不先归零就
        // 会接在框底后面。中间空一行是刻意的（与 MobaXterm 同样的呼吸感）。
        expect(text.substring(motdAt - 5, motdAt), '┘\r\n\r\n',
            reason: '框底 → 空行 → 登录信息从第 0 列起，中间不能夹提示符或空格');
      } finally {
        ssh.dispose();
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    });

    test('订阅之后的实时输出照常送达', () async {
      final ssh = SSHService(HostConfig.create(
        id: 'late-live',
        name: 'fixture',
        host: '127.0.0.1',
        port: server.port,
        username: 'tester',
        authType: 'password',
      ));
      try {
        await ssh
            .connect(password: 'pw', columns: 70)
            .timeout(const Duration(seconds: 25));

        final out = StringBuffer();
        final sub = ssh.output.listen(out.write);
        try {
          final result = await ssh
              .executeAndWait('uname -a', timeout: const Duration(seconds: 20));
          await Future<void>.delayed(const Duration(milliseconds: 200));
          expect(result.stdout, contains('Linux fakebox'));

          final text = out.toString();
          expect(text, contains('Linux fakebox'),
              reason: '转发链必须把命令回显也送出去');
          expect(text, contains('SSH session to tester@127.0.0.1'),
              reason: '补发的横幅与实时输出要共存');
        } finally {
          await sub.cancel();
        }
      } finally {
        ssh.dispose();
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    });
  }, skip: python == null ? '需要 python3 + paramiko 才能跑真实 SSH 夹具' : false);
}

int _count(String haystack, String needle) =>
    RegExp(RegExp.escape(needle)).allMatches(haystack).length;
