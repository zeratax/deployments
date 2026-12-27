"""Hands out the kernel's connection table, for traffic.py. The table takes CAP_NET_ADMIN, which could also
rewrite the firewall. So it is here, where nothing from outside is read, and not where text is parsed.

One word per connection: "list" answers the whole table, "events" new and ended connections as they
happen, for as long as the other side listens.
"""

import subprocess
import sys
import threading

import sock

OUT = ("-o", "extended,id")
COMMANDS = {
    "list": [["conntrack", "-L", "-f", family, *OUT] for family in ("ipv4", "ipv6")],
    "events": [["conntrack", "-E", "-e", "NEW,DESTROY", "-b", "4194304", *OUT]],
}


def one(conn):
    with conn:
        conn.settimeout(10)
        try:
            word = conn.makefile("rb").readline(16).decode("ascii", "replace").strip()
            conn.settimeout(None)
            for cmd in COMMANDS.get(word, []):
                p = subprocess.run(cmd, stdin=subprocess.DEVNULL, stdout=conn, stderr=subprocess.DEVNULL)
                if p.returncode:
                    return
            if word == "list":
                conn.sendall(b"complete\n")  # without it the list was cut off, and says nothing
        except OSError:
            pass


if __name__ == "__main__":
    listener = sock.listening()
    print("ready", file=sys.stderr, flush=True)
    while True:
        threading.Thread(target=one, args=(listener.accept()[0],), daemon=True).start()
