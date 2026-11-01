# NixOS port of ../ugos-original/user-units/archive-browser-healthcheck.sh, packaged by
# ../user-services.nix. Logic unchanged (shebang and `set -uo pipefail` moved into the packaging).
#
# Restart archive-browser-backend when it has WEDGED.
#
# The failure this exists for (seen 2026-10-02, -10-24 and -10-25): the uvicorn
# --reload worker dies, the supervisor blocks in a futex waiting on it and never
# respawns, but it KEEPS THE LISTENING SOCKET. Connections are accepted by the
# kernel and answered by nobody, so clients hang forever instead of erroring.
#
# systemd cannot see this on its own. Type=simple makes the MainPID the
# `nix develop` / `uv run` wrapper, which is still perfectly alive, so
# Restart=on-failure never fires. The only honest probe is from the OUTSIDE:
# does the port actually answer?
#
# Two consecutive failures, not one. A single timeout is a normal event here —
# a scan, a cold /display/ generation or an ffprobe burst can block the loop
# past the timeout, and restarting on that would cut a real request short and
# could interrupt playback on the phone.


URL="http://127.0.0.1:8234/api/health"
UNIT="archive-browser-backend.service"
STATE="${XDG_RUNTIME_DIR:-/tmp}/archive-browser-healthcheck.fails"
# Generous: a loaded box answers /api/health in ~1 ms, so 15 s means wedged,
# not busy.
TIMEOUT=15
# Restart only after this many consecutive failures.
THRESHOLD=2

# Never probe a unit that is still legitimately starting. Coming up through
# `nix develop` takes ~25 s, and a probe that lands in that window records a
# failure for a backend that is doing nothing wrong (observed on the very
# first run of this timer). Without this guard, a box slow enough to push
# startup past the probe interval would fail twice in a row, restart, and
# loop — the watchdog becoming the outage. Monotonic, so a wall-clock jump
# (this is a DST-switching box) cannot make a fresh unit look old.
GRACE=90
started_us=$(systemctl --user show "$UNIT" -p ActiveEnterTimestampMonotonic --value 2>/dev/null || echo 0)
now_us=$(awk '{printf "%d", $1 * 1000000}' /proc/uptime 2>/dev/null || echo 0)
if [ "${started_us:-0}" -gt 0 ] && [ "$now_us" -gt 0 ]; then
    age=$(( (now_us - started_us) / 1000000 ))
    if [ "$age" -ge 0 ] && [ "$age" -lt "$GRACE" ]; then
        echo "archive-browser: ${age}s since start (grace ${GRACE}s) — not probing yet"
        rm -f "$STATE"
        exit 0
    fi
fi

if curl -sf --max-time "$TIMEOUT" -o /dev/null "$URL"; then
    # Healthy — clear any streak so unrelated blips never accumulate into a
    # restart days apart.
    [ -f "$STATE" ] && rm -f "$STATE"
    exit 0
fi

fails=$(( $(cat "$STATE" 2>/dev/null || echo 0) + 1 ))
echo "$fails" > "$STATE"

if [ "$fails" -lt "$THRESHOLD" ]; then
    echo "archive-browser: health probe failed ($fails/$THRESHOLD) — waiting for confirmation"
    exit 0
fi

# Report the evidence BEFORE restarting: once the unit is bounced, the state
# that explains why is gone. Recv-Q on the LISTEN socket is the tell — a
# non-zero queue is the wedge's signature.
#
# Every line of this is best-effort and must stay that way: a systemd unit's
# PATH is not an interactive shell's (pgrep/ps here come from a nix profile),
# and a missing diagnostic tool must never be the reason a wedged backend
# does not get restarted.
echo "archive-browser: health probe failed ${fails}x — restarting $UNIT"
{
    if command -v ss >/dev/null 2>&1; then
        ss -ltn 2>/dev/null | grep -E '(^|[[:space:]])0\.0\.0\.0:8234' | sed 's/^/  socket: /'
    fi
    if command -v pgrep >/dev/null 2>&1 && command -v ps >/dev/null 2>&1; then
        pgrep -f 'uvicorn backend.main:app' 2>/dev/null | while read -r p; do
            echo "  pid $p: $(ps -o stat=,etime=,time=,cmd= -p "$p" 2>/dev/null | cut -c1-110)"
        done
    fi
} || true

rm -f "$STATE"
systemctl --user restart "$UNIT"
