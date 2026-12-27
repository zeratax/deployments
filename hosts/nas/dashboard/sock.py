"""One JSON question, one JSON answer, over a unix socket: how the dashboard's three processes talk."""

import json
import os
import socket
import struct
import sys
import threading


def listening():
    """The socket systemd hands over (the .socket unit owns the path, its owner and its mode)."""
    if os.environ.get("LISTEN_PID") != str(os.getpid()) or os.environ.get("LISTEN_FDS") != "1":
        sys.exit("start me through my .socket unit")
    return socket.socket(fileno=3)


def peer_uid(conn):
    return struct.unpack("3i", conn.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))[1]


def serve(sock, answer):
    """answer(question, uid) -> anything JSON; what it raises goes back as {"error": …}."""

    def one(conn):
        with conn:
            conn.settimeout(10)
            try:
                line = conn.makefile("rb").readline(65536)
                question = json.loads(line)
                if not isinstance(question, dict):
                    raise ValueError("not an object")
                reply = answer(question, peer_uid(conn))
            except Exception as e:  # one bad question must not end the service
                reply = {"error": f"{type(e).__name__}: {e}"}
            try:
                conn.settimeout(10)
                conn.sendall(json.dumps(reply).encode() + b"\n")
            except OSError:
                pass

    while True:
        conn, _ = sock.accept()
        threading.Thread(target=one, args=(conn,), daemon=True).start()


def ask(path, question, timeout=10):
    with socket.socket(socket.AF_UNIX) as s:
        s.settimeout(timeout)
        s.connect(path)
        s.sendall(json.dumps(question).encode() + b"\n")
        reply = json.loads(s.makefile("rb").readline())
    if isinstance(reply, dict) and "error" in reply:
        raise RuntimeError(reply["error"])
    return reply
