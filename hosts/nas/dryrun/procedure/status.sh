#!/usr/bin/env bash
# dryrun-status: one screen of "where are we": dead-man deadlines, thermal guard, watchdog,
# step results, md/dm/overlay state and the physical-disk write counters. Read-only.
set -euo pipefail
shopt -s nullglob
: "${DR_FACTS:=/etc/dryrun/facts.env}"
# shellcheck source=/dev/null
. "$DR_FACTS"

echo "== $(uname -n), up $(uptime -p), $(date '+%F %T')"
for f in /run/dryrun-alive /run/dryrun-extend; do
	if [[ -e $f ]]; then echo "   $f: present"; else echo "   $f: absent"; fi
done
systemctl list-timers --all --no-pager 'dryrun-*' | sed 's/^/   /'

echo "== thermal guard ($(systemctl is-active dryrun-thermal-guard.service || true))"
[[ -r $DR_THERMAL_STATE ]] && sed 's/^/   /' "$DR_THERMAL_STATE"

echo "== watchdog"
echo "   watchdog0: $(cat /sys/class/watchdog/watchdog0/identity 2>/dev/null || echo none)" \
	"state=$(cat /sys/class/watchdog/watchdog0/state 2>/dev/null || echo -)" \
	"timeout=$(cat /sys/class/watchdog/watchdog0/timeout 2>/dev/null || echo -)s;" \
	"systemd last ping: $(systemctl show -p WatchdogLastPingTimestamp --value)"

echo "== steps"
for s in /run/dryrun/*.status; do printf '   %-28s %s\n' "$(basename "$s" .status)" "$(cat "$s")"; done
if [[ -e /run/dryrun/04-check-pool1.rc ]]; then
	echo "   pool1 lowmem check: exit $(cat /run/dryrun/04-check-pool1.rc)"
elif systemctl is-active --quiet dryrun-check-pool1.service; then
	echo "   pool1 lowmem check: running since $(systemctl show -p ActiveEnterTimestamp --value dryrun-check-pool1.service)"
fi
if [[ -d /run/dryrun/05c ]]; then
	echo "   ownership inventory ($(systemctl is-active dryrun-inventory.service || true)):"
	for s in /run/dryrun/05c/*.status; do printf '     %-22s %s\n' "$(basename "$s" .status)" "$(cat "$s")"; done
fi

echo "== md / dm"
grep -E '^md' /proc/mdstat | sed 's/^/   /' || echo "   no md arrays"
dmsetup status 2>/dev/null | sed 's/^/   /' || true
findmnt -rn -o TARGET,SOURCE,OPTIONS | awk '$2 ~ "^/dev/(mapper/|md|dm-|sd|nvme)"' | sed 's/^/   /'

echo "== physical disks: ro, sectors written since boot"
for d in /sys/block/sd* /sys/block/nvme*n*; do
	read -r -a s <"$d/stat"
	printf '   %-10s ro=%s written=%s discarded=%s\n' "${d##*/}" "$(cat "$d/ro")" "${s[6]}" "${s[13]:-0}"
done
