#!/usr/bin/env bash
# shellcheck disable=SC2015 # ok/bad always return 0: `cond && ok || bad` is a safe if/else
# ugos-post-check.sh: run on UGOS after the dry run rebooted back into it. Read-only.
# Confirms UGOS came back exactly as before: pools mounted with ugacl, both pools still carry
# the UGACL incompat bit (0x4000000000000361), md arrays complete and idle, the backup timers
# scheduled, and the containers that ran before the kexec running (and healthy) again.
# Needs root (dump-super), so run it the same way as the launcher:
#   docker run --rm -it --privileged --pid=host -v /:/host debian:12 \
#     chroot /host /volume2/tmp/nixos-migration/dryrun/ugos-post-check.sh
set -euo pipefail

dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
flags_want='@incompatUgacl@'
fails=0
ok() { echo "PASS $*"; }
bad() {
	echo "FAIL $*"
	fails=$((fails + 1))
}
note() { echo "INFO $*"; }

((EUID == 0)) || {
	echo "run as root (see the header)" >&2
	exit 1
}
note "$(uname -n) $(uname -r), up $(uptime -p)"

for m in /volume1 /volume2 /home; do
	opts=$(awk -v m="$m" '$2 == m {print $4}' /proc/mounts)
	if [[ -z $opts ]]; then
		bad "$m is not mounted"
	elif [[ ,$opts, == *,ugacl,* ]]; then
		ok "$m mounted with ugacl"
	else
		bad "$m mounted without ugacl: $opts"
	fi
done

for lv in /dev/mapper/ug_*_pool*-volume1; do
	f=$(btrfs inspect-internal dump-super "$lv" | awk '$1 == "incompat_flags" {print $2}')
	if [[ $f == "$flags_want" ]]; then ok "$lv incompat_flags $f"; else bad "$lv incompat_flags $f, expected $flags_want"; fi
done

if grep -A2 '^md1 :' /proc/mdstat | grep '\[4/4\] \[UUUU\]' >/dev/null; then ok "md1 [4/4] [UUUU]"; else bad "md1 is not complete"; fi
if grep -A2 '^md2 :' /proc/mdstat | grep '\[1/1\] \[U\]' >/dev/null; then ok "md2 [1/1] [U]"; else bad "md2 is not complete"; fi
if grep -Eq 'resync|recovery|reshape' /proc/mdstat; then bad "an md resync/recovery is running"; else ok "no md resync"; fi

for t in restic-backup.timer restic-offsite.timer btrfs-scrub.timer; do
	if systemctl is-active --quiet "$t"; then ok "$t active"; else bad "$t not active"; fi
done
note "KExecWatchdogUSec=$(systemctl show -p KExecWatchdogUSec --value) (0 again after a fresh boot)"

before=$(find "$dir" -maxdepth 1 -name 'pre-kexec-*.txt' | sort | tail -1)
now_ps=$(docker ps -a --format '{{.Names}}\t{{.Status}}')
unhealthy=$(grep -c '(unhealthy)' <<<"$now_ps" || true)
starting=$(grep -c '(health: starting)' <<<"$now_ps" || true)
note "containers: $(grep -c $'\tUp ' <<<"$now_ps" || true) up of $(wc -l <<<"$now_ps"), $unhealthy unhealthy, $starting starting"
((unhealthy == 0)) && ok "no unhealthy container" || bad "unhealthy: $(grep '(unhealthy)' <<<"$now_ps" | cut -f1 | tr '\n' ' ')"
if [[ -n $before ]]; then
	missing=$(comm -23 <(grep $'\tUp ' "$before" | cut -f1 | sort) <(grep $'\tUp ' <<<"$now_ps" | cut -f1 | sort) | tr '\n' ' ')
	[[ -z ${missing// /} ]] && ok "every container that was up before the kexec is up again" ||
		bad "up before the kexec but not now: $missing"
else
	note "no pre-kexec-*.txt next to this script, cannot compare containers"
fi
((starting == 0)) || note "some healthchecks are still starting: run this again in a few minutes"

if ((fails == 0)); then echo "RESULT: PASS (UGOS is back as it was)"; else echo "RESULT: FAIL ($fails)"; fi
((fails == 0))
