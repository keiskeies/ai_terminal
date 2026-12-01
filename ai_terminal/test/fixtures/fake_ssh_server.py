"""最小 SSH 服务器（paramiko），只给 ssh_idle_keepalive_integration_test 用。

模拟 SSHService 建连时会做的事：exec 探测（echo OK / uname）+ 一条带
EXITCODE_<seq>_<nonce>: 标记协议的交互 PTY。端口由 --port 指定，0 表示由内核
分配并打印实际端口——避免各机器/CI 上端口被占用或被系统保留段拦掉。
"""
import argparse
import os
import re
import socket
import tempfile
import threading
import time

import paramiko

PROMPT = "tester@fakebox:~$ "


class Server(paramiko.ServerInterface):
    def __init__(self):
        self.lock = threading.Lock()
        self.kinds = {}   # chanid -> 'exec' | 'shell'
        self.no_clear = False  # 用户名 -noclear：不回清屏，用来测横幅的超时退回

    def check_auth_password(self, username, password):
        if username == "tester" or username == "tester-noclear":
            if password != "pw":
                return paramiko.AUTH_FAILED
            self.no_clear = username == "tester-noclear"
            return paramiko.AUTH_SUCCESSFUL
        return paramiko.AUTH_FAILED

    def check_channel_request(self, kind, chanid):
        return (
            paramiko.OPEN_SUCCEEDED
            if kind == "session"
            else paramiko.OPEN_FAILED_ADMINISTRATIVELY_PROHIBITED
        )

    def check_channel_pty_request(self, channel, term, width, height,
                                  pixelwidth, pixelheight, modes):
        return True

    def _mark(self, chanid, kind):
        with self.lock:
            self.kinds[chanid] = kind

    def check_channel_shell_request(self, channel):
        self._mark(channel.chanid, "shell")
        return True

    def check_channel_exec_request(self, channel, command):
        self._mark(channel.chanid, "exec")
        threading.Thread(
            target=self._run_exec, args=(channel, command), daemon=True
        ).start()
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

    @staticmethod
    def _run_exec(channel, command):
        try:
            text = command.decode("utf-8", "replace")
            if "uname" in text:
                out = "Linux x86_64\n"
            elif "echo OK" in text:
                out = "OK\n"
            else:
                out = ""
            if out:
                channel.sendall(out.encode())
            channel.send_exit_status(0)
        finally:
            channel.close()


def respond(chan, line, no_clear=False):
    """PTY 不是 shell：不做任何展开，只回答标记协议。"""
    # 真 shell 会把初始化串里的 printf 清屏渲染成真正的转义序列，登录横幅必须
    # 排在它之后，否则会被自己刚发的初始化串抹掉。这里照做，好让"横幅在清屏后"
    # 这条顺序在集成测试里可判定（不匹配时走的是另一条退回分支）。
    if "033[2J" in line and not no_clear:
        chan.sendall((chr(27) + "[2J" + chr(27) + "[H").encode())
    m = re.search(r'echo\s+"?(EXITCODE_[0-9A-Za-z_]+):', line)
    body = re.sub(r';?\s*echo\s+"?EXITCODE_[0-9A-Za-z_]+:.*$', "", line).strip()
    # 真 shell 对真命令会打印东西；断言关心的是命令输出能否送达调用方。
    if "uname" in body:
        chan.sendall(b"Linux fakebox 6.1.0 x86_64 GNU/Linux\r\n")
    if m:
        # 这里 $? 不会展开，所以所有命令都"退出码 0"。
        chan.sendall(("%s:0\r\n" % m.group(1)).encode())
    chan.sendall(PROMPT.encode())


def handle_session(chan, server):
    if server.kind_of(chan.chanid) != "shell":
        return  # exec 通道由 Server._run_exec 全权处理
    try:
        chan.sendall(("\r\n" + PROMPT).encode())
        buf = ""
        while True:
            data = chan.recv(1024)
            if not data:
                return
            buf += data.decode("utf-8", "replace").replace("\r\n", "\n")
            while "\n" in buf:
                line, _, buf = buf.partition("\n")
                respond(chan, line, server.no_clear)
    except Exception:
        pass


def serve(conn, host_key):
    transport = paramiko.Transport(conn)
    transport.add_server_key(host_key)
    server = Server()
    transport.start_server(server=server)
    while transport.is_active():
        try:
            chan = transport.accept(2.0)
        except Exception:
            return
        if chan is None:
            continue
        threading.Thread(
            target=handle_session, args=(chan, server), daemon=True
        ).start()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=0)
    ap.add_argument("--host-key", default="")
    args = ap.parse_args()

    key_path = args.host_key or os.path.join(
        tempfile.gettempdir(), "ai_terminal_fake_ssh_host_key"
    )
    if not os.path.exists(key_path):
        paramiko.RSAKey.generate(2048).write_private_key_file(key_path)
    host_key = paramiko.RSAKey(filename=key_path)

    listener = socket.socket()
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    listener.bind(("127.0.0.1", args.port))
    listener.listen(8)
    print("SSH_TEST_SERVER_READY %d" % listener.getsockname()[1], flush=True)
    while True:
        conn, _ = listener.accept()
        threading.Thread(
            target=serve, args=(conn, host_key), daemon=True
        ).start()


if __name__ == "__main__":
    main()
