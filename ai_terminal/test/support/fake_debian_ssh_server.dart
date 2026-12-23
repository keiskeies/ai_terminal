import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'package:ai_terminal/core/security/ssh_host_key_policy.dart';
import 'package:ai_terminal/core/security/ssh_host_key_store.dart';
import 'package:ai_terminal/core/security/ssh_host_key_verifier.dart';

/// 会推 Debian 真机建连登录信息的最小 SSH 夹具。
///
/// 从 ssh_connect_output_delivery_test.dart 抽出来，让同一个建连流既能喂给送达断言、
/// 也能喂给光栅化测试：两条判据共用同一份真实字节流，画面证据才不是另拿一段文本拼的。
///
/// 不借用 test/fixtures/fake_ssh_server.py：那份夹具归保活测试所有，改它等于动别人的
/// 测试资产。这里只需覆盖「连接期远端主动推一段登录信息」这一条。

/// 同步预检：`skip` 在注册用例时就要定，放 setUpAll 里判定只会得到假通过。
String? findPythonWithParamiko() {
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

class FakeDebianSshServer {
  FakeDebianSshServer(this.process, this.port);

  final Process process;
  final int port;

  static const _pySource = r'''
import argparse, re, socket, threading, time
import paramiko
from paramiko.transport import MSG_CHANNEL_SUCCESS, MSG_CHANNEL_FAILURE

# 通道请求应答的消息号（RFC 4254 §5.4：99 成功 / 100 失败）。直接取 paramiko 的常量，
# 别手写——最初手写成 91/92 是通道打开类消息号，应答永远认不出来。
_REPLY_TYPES = (MSG_CHANNEL_SUCCESS, MSG_CHANNEL_FAILURE)

# Debian 真机的建连登录信息（PAM 在 bash 之前写进 pty 的那一段）。正文故意用裸换行
# 分隔、结尾故意留悬挂回车：真 motd 就是两种行尾混用，补发时必须补齐成 CRLF，否则
# 整块会斜成阶梯。
LOGIN_INFO = ("\r\nLinux i78750k 6.12.115+deb13.1-amd64 #1 SMP PREEMPT_DYNAMIC Debian "
              "6.12.115-2 (2026-11-01) x86_64\r\n"
              "The programs included with the Debian GNU/Linux system are free software;\n"
              "the exact distribution terms for each program are described in the\n"
              "individual files in /usr/share/doc/*/copyright.\n\n"
              "Debian GNU/Linux comes with ABSOLUTELY NO WARRANTY, to the extent\n"
              "permitted by applicable law.\n"
              "Last login: Mon Nov 30 11:28:15 2026 from 192.168.1.10\r\r\n")
PROMPT = "tester@fakebox:~$ "


class _ReplyAwareTransport(paramiko.Transport):
    """在通道请求应答（CHANNEL_SUCCESS/FAILURE）真正写出后通知等待方。

    paramiko 的传输线程在 ServerInterface 回调返回后才发应答，而回调里/刚 accept 出来的
    处理线程若抢在前面写输出或关通道，应答就会落在关闭之后，客户端收到
    "Channel closed before receiving request reply"（实测约 1/3）。
    paramiko 没有暴露应答已发送的钩子，这里包一层 _send_user_message：
    返回时字节已写入 socket，此刻 set 的事件才可信。
    """

    def __init__(self, sock):
        super().__init__(sock)
        self._replies_lock = threading.Lock()
        self._reply_events = {}

    def expect_request_reply(self, remote_chanid):
        ev = threading.Event()
        with self._replies_lock:
            self._reply_events[remote_chanid] = ev
        return ev

    def _send_user_message(self, data):
        super()._send_user_message(data)
        try:
            raw = data.asbytes()
        except Exception:
            return
        if len(raw) >= 5 and raw[0] in _REPLY_TYPES:
            chan = int.from_bytes(raw[1:5], "big")
            with self._replies_lock:
                ev = self._reply_events.pop(chan, None)
            if ev is not None:
                ev.set()


class Server(paramiko.ServerInterface):
    def __init__(self, transport):
        self.lock = threading.Lock()
        self.kinds = {}
        self.replies = {}
        self.transport = transport

    def check_auth_password(self, username, password):
        if username == "tester" and password == "pw":
            return paramiko.AUTH_SUCCESSFUL
        return paramiko.AUTH_FAILED

    def check_channel_request(self, kind, chanid):
        return (paramiko.OPEN_SUCCEEDED if kind == "session"
                else paramiko.OPEN_FAILED_ADMINISTRATIVELY_PROHIBITED)

    def check_channel_pty_request(self, channel, term, width, height,
                                  pixelwidth, pixelheight, modes):
        return True

    def _track(self, chanid, kind, channel):
        with self.lock:
            self.kinds[chanid] = kind
            self.replies[chanid] = self.transport.expect_request_reply(
                channel.remote_chanid)

    def wait_reply(self, chanid, timeout=3.0):
        with self.lock:
            ev = self.replies.pop(chanid, None)
        # 看不到应答（将来 paramiko 改了内部消息形态）不卡死夹具，按旧行为放行
        if ev is None:
            return True
        return ev.wait(timeout)

    def check_channel_shell_request(self, channel):
        self._track(channel.chanid, "shell", channel)
        return True

    def check_channel_exec_request(self, channel, command):
        self._track(channel.chanid, "exec", channel)
        threading.Thread(target=self._run_exec, args=(channel, command),
                         daemon=True).start()
        return True

    def kind_of(self, chanid, wait=3.0):
        # accept() 可能早于 shell-req/exec-req 返回，所以轮询而不是等事件。
        deadline = time.time() + wait
        while time.time() < deadline:
            with self.lock:
                kind = self.kinds.get(chanid)
            if kind is not None:
                return kind
            time.sleep(0.02)
        return None

    def _run_exec(self, channel, command):
        # 等 exec 的 CHANNEL_SUCCESS 写出后再回结果并关通道
        if not self.wait_reply(channel.chanid):
            return
        try:
            text = command.decode("utf-8", "replace")
            if "uname" in text:
                channel.sendall(b"Linux x86_64\n")
            elif "echo OK" in text:
                channel.sendall(b"OK\n")
            channel.send_exit_status(0)
        finally:
            channel.close()


def handle(chan, server):
    # 登录信息只属于交互 shell：exec 探测通道的输出会被 parse 成 _osInfo，串进去就把
    # 建连探测搞坏了。
    if server.kind_of(chan.chanid) != "shell":
        return
    # 等 shell 的 CHANNEL_SUCCESS 写出再推登录信息，避免应答落在输出之后被拒
    if not server.wait_reply(chan.chanid):
        return
    try:
        chan.sendall(LOGIN_INFO.encode())
        buf = ""
        while True:
            data = chan.recv(1024)
            if not data:
                return
            buf += data.decode("utf-8", "replace").replace("\r\n", "\n")
            while "\n" in buf:
                line, _, buf = buf.partition("\n")
                if "033[2J" in line:
                    chan.sendall((chr(27) + "[2J" + chr(27) + "[H").encode())
                m = re.search(r'echo\s+"?(EXITCODE_[0-9A-Za-z_]+):', line)
                body = re.sub(r';?\s*echo\s+"?EXITCODE_[0-9A-Za-z_]+:.*$', "",
                              line).strip()
                if "uname" in body:
                    chan.sendall(b"Linux fakebox 6.1.0 x86_64 GNU/Linux\r\n")
                if m:
                    chan.sendall(("%s:0\r\n" % m.group(1)).encode())
                chan.sendall(PROMPT.encode())
    except Exception:
        pass


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=0)
    args = ap.parse_args()
    key = paramiko.RSAKey.generate(2048)
    srv = socket.socket()
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", args.port))
    srv.listen(8)
    print("FAKE_DEBIAN_SERVER_READY %d" % srv.getsockname()[1], flush=True)
    while True:
        try:
            conn, _ = srv.accept()
        except Exception:
            return
        transport = _ReplyAwareTransport(conn)
        transport.add_server_key(key)
        # 每条连接一个 Server：kinds 按 chanid 记通道类型，chanid 只在单条连接内唯一，
        # 共用一个实例会把上一条连接的记录算到这一条头上。
        server = Server(transport)
        transport.start_server(server=server)
        while transport.is_active():
            try:
                chan = transport.accept(2.0)
            except Exception:
                break
            if chan is None:
                continue
            threading.Thread(target=handle, args=(chan, server),
                             daemon=True).start()


main()
''';

  static Future<FakeDebianSshServer> start(String python) async {
    final dir = await Directory.systemTemp.createTemp('fake_debian_ssh_');
    final script = File('${dir.path}/fake_debian_ssh_server.py');
    await script.writeAsString(_pySource);
    final proc = await Process.start(python, [script.path, '--port', '0']);
    unawaited(proc.stderr
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .forEach((l) => debugPrint('[fake-debian-ssh] $l')));
    final ready = proc.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .firstWhere((l) => l.startsWith('FAKE_DEBIAN_SERVER_READY'),
            orElse: () => '');
    final line =
        await ready.timeout(const Duration(seconds: 45), onTimeout: () {
      throw StateError('内联 SSH 夹具未在 45s 内就绪');
    });
    final port = int.parse(line.split(RegExp(r'\s+'))[1]);
    return FakeDebianSshServer(proc, port);
  }

  Future<void> stop() async {
    process.kill(ProcessSignal.sigterm);
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}

/// 夹具用自签密钥，测试进程里没有 UI，主机身份确认整体放行。
class AlwaysTrustSshHostVerifier extends SshHostKeyVerifier {
  AlwaysTrustSshHostVerifier() : super(store: SshHostKeyStore());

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
