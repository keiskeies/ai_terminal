"""假 SSH 服务器前面的 TCP 代理，带"黑洞"开关。

- 数据端口：App 连这里，转发到 upstream（假 SSH 服务器）
- 控制端口：收 blackhole / resume / status / quit

黑洞 = 两个方向都不再转发，但 TCP 连接保持打开。这正是用户遇到的故障形态：
链路半开，写入不报错，读取永不响应，只有主动保活探测能发现。
两个端口都由内核分配并打印，避免端口占用与系统保留段冲突。
"""
import argparse
import socket
import threading

state = {"blackhole": False}
sessions = []


def drain_dead(a, b):
    # 黑洞期间仍要持续读，否则 App 的写入卡在自己的发送缓冲里，
    # 就不像一条"静默的链路"了。
    try:
        while True:
            data = a.recv(4096)
            if not data:
                return
            if not state["blackhole"]:
                b.sendall(data)
    except Exception:
        pass


def handle(conn, upstream):
    try:
        up = socket.create_connection(upstream)
    except Exception:
        conn.close()
        return
    sessions.append((conn, up))
    threading.Thread(target=drain_dead, args=(conn, up), daemon=True).start()
    threading.Thread(target=drain_dead, args=(up, conn), daemon=True).start()


def ctrl(sock):
    while True:
        try:
            c, _ = sock.accept()
        except Exception:
            return
        try:
            cmd = c.recv(64).decode().strip()
        except Exception:
            cmd = ""
        if cmd == "blackhole":
            state["blackhole"] = True
            c.sendall(b"OK blackhole\n")
        elif cmd == "resume":
            state["blackhole"] = False
            c.sendall(b"OK resume\n")
        elif cmd == "status":
            c.sendall(
                ("state=%s\n" % ("black" if state["blackhole"] else "live")).encode()
            )
        elif cmd == "quit":
            c.sendall(b"BYE\n")
            c.close()
            for a, b in list(sessions):
                try:
                    a.close()
                    b.close()
                except Exception:
                    pass
            import os

            os._exit(0)
        else:
            c.sendall(b"?\n")
        c.close()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--upstream-host", default="127.0.0.1")
    ap.add_argument("--upstream-port", type=int, required=True)
    args = ap.parse_args()

    ctrl_sock = socket.socket()
    ctrl_sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    ctrl_sock.bind(("127.0.0.1", 0))
    ctrl_sock.listen(4)

    data_sock = socket.socket()
    data_sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    data_sock.bind(("127.0.0.1", 0))
    data_sock.listen(8)

    print(
        "PROXY_READY %d %d"
        % (data_sock.getsockname()[1], ctrl_sock.getsockname()[1]),
        flush=True,
    )
    threading.Thread(target=ctrl, args=(ctrl_sock,), daemon=True).start()
    while True:
        conn, _ = data_sock.accept()
        threading.Thread(
            target=handle,
            args=(conn, (args.upstream_host, args.upstream_port)),
            daemon=True,
        ).start()


if __name__ == "__main__":
    main()
