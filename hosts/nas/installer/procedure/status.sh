#!/usr/bin/env bash
# installer-status: one screen of "where are we": dead-man deadlines and the hold, thermal
# guard, watchdog, step results, the write allowlist, md/dm/mounts, the cutover markers on
# pool2, and the per-disk write counters. Read-only.
set -euo pipefail
shopt -s nullglob
: "${DR_FACTS:=/etc/installer/facts.env}"
# shellcheck source=/dev/null
. "$DR_FACTS"
run=$DR_RUN

echo "== $(uname -n), up $(uptime -p), $(date '+%F %T')"
for f in "/run/$DR_NAME-alive" "/run/$DR_NAME-extend"; do
	if [[ -e $f ]]; then echo "   $f: touched $(($(date +%s) - $(stat -c %Y "$f")))s ago"; else echo "   $f: absent"; fi
done
holds=("$DR_HOLD_DIR"/*)
if ((${#holds[@]} > 0)); then
	echo "   HELD (no automatic reboot):"
	for h in "${holds[@]}"; do echo "     ${h##*/}: $(cat "$h")"; done
else
	echo "   not held: dead-man and thermal guard reboot (into UGOS, the pools are untouched)"
fi
systemctl list-timers --all --no-pager "$DR_NAME-*" | sed 's/^/   /'

echo "== thermal guard ($(systemctl is-active "$DR_NAME-thermal-guard.service" || true))"
[[ -r $DR_THERMAL_STATE ]] && sed 's/^/   /' "$DR_THERMAL_STATE"
echo "== firmware setup on the next boot (BOOT_TO_FW_UI, armed from 03 until 05's rescue entry and for the rollback's dd)"
osi() { # <OsIndications|OsIndicationsSupported>: its value, 0 if unset
	local f=/sys/firmware/efi/efivars/$1-8be4df61-93ca-11d2-aa0d-00e098032b8c
	if [[ -r $f ]]; then printf '%d\n' "0x$(tail -c +5 "$f" | od -An -t x8 -N 8 | tr -d ' \n')"; else echo 0; fi
}
if (($(osi OsIndicationsSupported) & 1)); then
	if (($(osi OsIndications) & 1)); then echo "   ARMED: the next reset or reboot stops in the firmware setup"; else echo "   not armed"; fi
else
	echo "   not offered by this firmware"
fi
echo "== watchdog"
echo "   watchdog0: $(cat /sys/class/watchdog/watchdog0/identity 2>/dev/null || echo none)" \
	"state=$(cat /sys/class/watchdog/watchdog0/state 2>/dev/null || echo -)" \
	"timeout=$(cat /sys/class/watchdog/watchdog0/timeout 2>/dev/null || echo -)s;" \
	"systemd last ping: $(systemctl show -p WatchdogLastPingTimestamp --value)"

echo "== steps"
running=$(systemctl list-units --no-legend --plain 'installer-0[2-6]-*.service' 'installer-rollback-to-ugos.service' 2>/dev/null | awk '{print $1}' | tr '\n' ' ')
[[ -z ${running// /} ]] || echo "   RUNNING (detached; installer-wait <step>): $running"
for s in "$run"/*.status; do printf '   %-26s %s\n' "$(basename "$s" .status)" "$(cat "$s")"; done
if mountpoint -q /volume2 && [[ -d $DR_STATE_DIR ]]; then
	echo "   on pool2 ($DR_STATE_DIR): $(find "$DR_STATE_DIR" -maxdepth 1 -type f -printf '%f ')"
fi
echo "== write allowlist ($DR_RW_ALLOW: kind, name, diskseq, by-id, step, epoch, reason)"
if [[ -s $DR_RW_ALLOW ]]; then sed 's/^/   /' "$DR_RW_ALLOW"; else echo "   empty: every disk read-only"; fi

echo "== md / dm / mounts"
grep -E '^md' /proc/mdstat | sed 's/^/   /' || echo "   no md arrays"
dmsetup info -c --noheadings -o name,attr 2>/dev/null | sed 's/^/   /' || true
findmnt -rn -o TARGET,SOURCE,OPTIONS | awk '$2 ~ "^/dev/(mapper/|md|dm-|sd|nvme)"' | sed 's/^/   /'

echo "== physical disks: ro, sectors written since boot"
for d in /sys/block/sd* /sys/block/nvme*n*; do
	read -r -a s <"$d/stat"
	printf '   %-10s diskseq=%s ro=%s written=%s discarded=%s\n' "${d##*/}" "$(cat "$d/diskseq" 2>/dev/null || echo -)" "$(cat "$d/ro")" "${s[6]}" "${s[13]:-0}"
	for p in "$d"/"${d##*/}"*; do
		[[ -e $p/partition ]] || continue
		read -r -a s <"$p/stat"
		((s[6] + ${s[13]:-0} == 0)) || printf '     %-12s ro=%s written=%s\n' "${p##*/}" "$(cat "$p/ro")" "${s[6]}"
	done
done
