#!/usr/bin/env bash
# dryrun-status: one screen of "where are we": dead-man deadlines, thermal guard, watchdog,
# step results, md/dm/overlay state and the physical-disk write counters. Read-only.
set -euo pipefail
shopt -s nullglob
: "${DR_FACTS:=/etc/dryrun/facts.env}"
# shellcheck source=/dev/null
. "$DR_FACTS"

echo "== $(uname -n), up $(uptime -p), $(date '+%F %T')"
if [[ -e /run/dryrun-alive ]]; then echo "   /run/dryrun-alive: present"; else echo "   /run/dryrun-alive: absent"; fi
if [[ -e /run/dryrun-extend ]]; then
	age=$(($(date +%s) - $(stat -c %Y /run/dryrun-extend)))
	left=$((DR_DEADMAN_EXTEND_VALID - age))
	if ((left > 0)); then
		echo "   /run/dryrun-extend: touched ${age}s ago, holds the cap for $((left / 60)) more min (touch it to renew)"
	else
		echo "   /run/dryrun-extend: EXPIRED (touched ${age}s ago, valid ${DR_DEADMAN_EXTEND_VALID}s); the cap reboots at its next check"
	fi
else
	echo "   /run/dryrun-extend: absent"
fi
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
for n in 2 1; do
	u=dryrun-check-pool$n.service
	if [[ -s /run/dryrun/04-check-pool$n.rc ]]; then
		echo "   pool$n btrfs check: exit $(cat "/run/dryrun/04-check-pool$n.rc")"
	elif systemctl is-active --quiet "$u"; then
		echo "   pool$n btrfs check: running since $(systemctl show -p ActiveEnterTimestamp --value "$u")"
	elif [[ $(systemctl show -p Result --value "$u" 2>/dev/null) =~ ^(timeout|oom-kill|signal)$ ]]; then
		echo "   pool$n btrfs check: stopped by its cap ($(systemctl show -p Result --value "$u"))"
	fi
done
for u in dryrun-dockerd dryrun-docker-watch; do
	if systemctl is-active --quiet "$u"; then echo "   $u: running"; fi
done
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
