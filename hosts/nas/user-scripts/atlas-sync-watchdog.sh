# NixOS port of ../ugos-original/user-units/watchdog.sh (was ~/.obsidian-sync/watchdog.sh), packaged by
# ../user-services.nix. Logic unchanged (shebang and `set -uo pipefail` moved into the packaging).
#
# Restart atlas-sync if it has silently wedged.
#
# The failure this exists for (2026-08-02 → 2026-08-04): `ob sync --continuous` kept
# running — process alive, .sync.lock still being refreshed, unit "active (running)" —
# but it had lost its connection to the remote and never reconnected. It synced
# nothing in either direction for 2.5 days. systemd's Restart=on-failure never fired
# because the process never failed; it just stopped doing its job. Nothing on this box
# noticed, and the home-briefing page spent two mornings blaming the HA box for a
# fault that was local.
#
# Liveness signal: a healthy `ob sync --continuous` writes "Fully synced" to the
# journal every ~30s. The wedged process wrote nothing at all. Silence for WINDOW
# therefore means wedged — and because it keys on the *process's own heartbeat*
# rather than on vault content changing, a genuinely quiet night is not a false
# positive.

# Overridable so the firing path can be exercised without waiting 15 min for silence.
UNIT="${WATCHDOG_UNIT:-atlas-sync.service}"
WINDOW="${WATCHDOG_WINDOW:-15min}"
SETTLE_S="${WATCHDOG_SETTLE_S:-120}"  # grace after a (re)start before the unit is judged

log() { echo "atlas-sync-watchdog: $*"; }

# A unit that just started hasn't had time to emit its first heartbeat. Without this
# guard a restart could loop: restart -> no output yet -> restart again.
started_us=$(systemctl --user show "$UNIT" -p ActiveEnterTimestampMonotonic --value 2>/dev/null)
started_us=${started_us:-0}
if [ "$started_us" -gt 0 ] 2>/dev/null; then
    now_us=$(awk '{printf "%.0f", $1 * 1000000}' /proc/uptime)
    age_s=$(( (now_us - started_us) / 1000000 ))
    if [ "$age_s" -lt "$SETTLE_S" ]; then
        log "started ${age_s}s ago (<${SETTLE_S}s) — too early to judge, skipping"
        exit 0
    fi
fi

if journalctl --user -u "$UNIT" --since "-$WINDOW" -q -o cat 2>/dev/null | grep -q .; then
    exit 0  # heartbeat present — healthy, stay quiet
fi

log "no output in $WINDOW — silent wedge, restarting $UNIT"
systemctl --user restart "$UNIT"
rc=$?
log "restart issued (rc=$rc)"
exit "$rc"
