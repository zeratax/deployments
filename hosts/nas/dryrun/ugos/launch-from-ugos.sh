#!/usr/bin/env bash
# launch-from-ugos.sh: boot the NAS dry-run image from running UGOS via kexec.
#
# Runs ON UGOS as root and needs no nix: besides UGOS's own systemctl/busctl/mdadm/btrfs and
# coreutils it only uses files from its own directory (bzImage, initrd, cmdline, a static
# kexec). Agents get root on UGOS only through docker:
#   docker run --rm -it --privileged --pid=host -v /:/host debian:12 \
#     chroot /host /volume2/tmp/nixos-migration/dryrun/launch-from-ugos.sh --check
#
# It refuses while a restic job runs, between 03:00 and 05:30, unless md1 and md2 are complete
# and idle, and while a btrfs balance or scrub runs on a pool. It checks that this is the right
# box and the tree is intact, that systemd's bus answers, prints the plan, loads the image with
# `kexec -l` and runs `systemctl kexec`: a clean UGOS shutdown (containers stop, pools
# unmount, md stops), then the jump into the image.
#
# The hardware watchdog is NOT armed across the jump. KExecWatchdogUSec (set here, runtime
# only) covers UGOS's own shutdown, but UGOS's it87_wdt stops the timer at the kexec itself
# (watchdog_stop_on_reboot). The image arms it again from its initrd, seconds after its kernel
# starts. A hang in between needs a human at the power button (RUNBOOK).
#
# Usage: launch-from-ugos.sh [--check] [--yes] [--alive SPAN] [--cap SPAN] [--kexec-watchdog SPAN|off]
#   --check           run every check and a kexec load/unload, then stop (changes nothing)
#   --yes             do not ask for confirmation
#   --alive SPAN      dead-man: reboot unless /run/dryrun-alive exists SPAN after boot (default @aliveDefault@)
#   --cap SPAN        dead-man: hard cap after boot unless /run/dryrun-extend is fresh (default @capDefault@)
#   --kexec-watchdog  KExecWatchdogUSec for UGOS's shutdown (default @kexecWatchdog@; "off" = leave it)
set -euo pipefail

dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
product='@productName@'
mac='@nicMac@'
check_only=0 yes=0 kexec_wd='@kexecWatchdog@'
alive='@aliveDefault@' cap='@capDefault@' extra=()

die() {
	echo "REFUSED: $*" >&2
	exit 1
}
span_ok() { [[ $1 =~ ^[0-9]+(s|min|h)$ ]]; }
span_secs() {
	local n=${1%%[a-z]*}
	case ${1#"$n"} in
	s) echo "$n" ;;
	min) echo $((n * 60)) ;;
	h) echo $((n * 3600)) ;;
	esac
}

while (($#)); do
	case $1 in
	--check) check_only=1 ;;
	--yes) yes=1 ;;
	--alive | --cap)
		span_ok "${2:-}" || die "$1 needs a span like 30min or 6h"
		if [[ $1 == --alive ]]; then alive=$2; else cap=$2; fi
		extra+=("dryrun.${1#--}=$2")
		shift
		;;
	--kexec-watchdog)
		[[ ${2:-} == off ]] || span_ok "${2:-}" || die "--kexec-watchdog needs a span like 10min, or off"
		kexec_wd=$2
		shift
		;;
	*) die "unknown argument $1 (see the header of $0)" ;;
	esac
	shift
done

((EUID == 0)) || die "run as root (see the docker command in the header)"
cd "$dir"
echo "== checking the tree in $dir"
sha256sum --quiet -c SHA256SUMS || die "tree is incomplete or corrupt (SHA256SUMS mismatch): copy it again"
[[ -x ./kexec ]] || die "./kexec is not executable"

echo "== checking that this is the NAS"
[[ $(cat /sys/class/dmi/id/product_name 2>/dev/null) == "$product" ]] ||
	die "DMI product is '$(cat /sys/class/dmi/id/product_name 2>/dev/null)', not '$product'"
grep -qix "$mac" /sys/class/net/*/address || die "no interface with MAC $mac"

echo "== checking that nothing important is running"
now=$(date +%H%M)
((10#$now < 300 || 10#$now >= 530)) || die "it is $(date +%H:%M): 03:00-05:30 belongs to restic and the scrub"
for u in restic-backup.service restic-offsite.service; do
	case $(systemctl show -p ActiveState --value "$u" 2>/dev/null) in
	active | activating | deactivating | reloading) die "$u is running: let it finish" ;;
	esac
done
if pgrep -x restic >/dev/null; then die "a restic process is running: $(pgrep -ax restic | head -3)"; fi

echo "== checking the arrays: complete, in sync, idle"
command -v mdadm >/dev/null || die "mdadm not found: cannot check the arrays"
md_with_uuid() { # <array uuid>: the assembled mdN with that UUID
	local d
	for d in /sys/block/md*; do
		[[ -e $d ]] || continue
		if [[ $(mdadm --detail --export "/dev/${d##*/}" 2>/dev/null | sed -n 's/^MD_UUID=//p') == "$1" ]]; then
			echo "${d##*/}"
			return 0
		fi
	done
	return 1
}
check_array() { # <label> <uuid> <member count>
	local md got want u='' i
	md=$(md_with_uuid "$2") || die "$1 (UUID $2) is not assembled; UGOS should be running it (see /proc/mdstat)"
	for ((i = 0; i < $3; i++)); do u+=U; done
	want="[$3/$3] [$u]"
	got=$(awk -v md="$md" '$1 == md { f = 1; next }
		f && match($0, /\[[0-9]+\/[0-9]+\] \[[U_]+\]/) { print substr($0, RSTART, RLENGTH); exit }' /proc/mdstat)
	[[ $got == "$want" ]] || die "$1 ($md) is ${got:-unreadable in /proc/mdstat}, not $want: let UGOS repair it first"
	[[ $(cat "/sys/block/$md/md/degraded" 2>/dev/null) == 0 ]] || die "$1 ($md) reports itself degraded"
	[[ $(cat "/sys/block/$md/md/sync_action" 2>/dev/null) == idle ]] ||
		die "$1 ($md) is busy (sync_action $(cat "/sys/block/$md/md/sync_action" 2>/dev/null)): wait until it is idle"
	echo " $1 = $md $got, sync_action idle"
}
check_array md1 '@md1Uuid@' '@md1Devices@'
check_array md2 '@md2Uuid@' '@md2Devices@'
for v in /volume1 /volume2; do
	if ! mountpoint -q "$v"; then
		echo " $v not mounted, so no balance or scrub can run on it"
		continue
	fi
	brc=0
	bal=$(btrfs balance status "$v" 2>&1) || brc=$?
	case $brc in
	0) ;;
	1) die "a btrfs balance is running or paused on $v: $bal" ;;
	*) die "cannot tell whether a balance runs on $v (btrfs balance status exited $brc: $bal)" ;;
	esac
	if btrfs scrub status "$v" 2>/dev/null | grep -Ei '^status:[[:space:]]+running|running for' >/dev/null; then
		die "a btrfs scrub is running on $v: 'btrfs scrub cancel $v' first ('btrfs scrub resume $v' after UGOS is back)"
	fi
	echo " $v: no balance, no scrub"
done

echo "== checking kexec support"
[[ -e /sys/kernel/kexec_loaded ]] || die "kernel has no kexec support"
[[ $(cat /proc/sys/kernel/kexec_load_disabled 2>/dev/null || echo 0) == 0 ]] || die "kexec_load_disabled is set"
need=$((($(stat -L -c %s initrd) + $(stat -L -c %s bzImage)) * 2 / 1024))
avail=$(awk '/MemAvailable/ {print $2}' /proc/meminfo)
((avail > need)) || die "MemAvailable ${avail} kB is too low to stage the image (want > ${need} kB)"

# The same bus calls the real launch makes, so --check catches a broken bus or a read-only
# property here and not halfway through the launch.
echo "== checking systemd's bus"
mgr=(org.freedesktop.systemd1 /org/freedesktop/systemd1 org.freedesktop.systemd1.Manager)
reply=$(busctl get-property "${mgr[@]}" KExecWatchdogUSec 2>&1) || die "busctl get-property KExecWatchdogUSec failed: $reply"
[[ $reply =~ ^t\ ([0-9]+)$ ]] || die "unexpected busctl reply for KExecWatchdogUSec: $reply"
kwd_before=${BASH_REMATCH[1]}
busctl introspect "${mgr[@]}" 2>/dev/null | grep -E '^\.KExecWatchdogUSec[[:space:]].*writable' >/dev/null ||
	die "KExecWatchdogUSec is not writable over the bus"
shown=$(systemctl show -p KExecWatchdogUSec --value 2>&1) || die "systemctl show KExecWatchdogUSec failed: $shown"
echo " KExecWatchdogUSec: busctl t $kwd_before (writable), systemctl $shown"

cmdline="$(cat cmdline)${extra[*]:+ ${extra[*]}}"
wd_desc="UGOS's shutdown is watched for $kexec_wd (KExecWatchdogUSec); then UGOS's it87_wdt stops the timer"
[[ $kexec_wd == off ]] && wd_desc="KExecWatchdogUSec stays at UGOS's value; UGOS's it87_wdt stops the timer"
cat <<EOF

== plan
 1. systemctl kexec: UGOS shuts down cleanly (containers stop, pools unmount, md arrays stop).
    $wd_desc at the kexec itself.
 2. the dry-run kernel boots straight from RAM (no firmware, no disk writes). Its initrd arms
    the hardware watchdog again (10 min) within seconds. A hang before that, from UGOS's last
    shutdown steps to the image's early boot, needs someone at the power button.
 3. the image comes up as nas-dryrun on 192.168.178.161 (static) with sshd for root over IPv4
    from the LAN (CA certificate with principal jonaa, or surface's key); every disk read-only
 4. ssh in and   touch /run/dryrun-alive   or it reboots into UGOS
    $alive after boot; hard cap $cap after boot, unless /run/dryrun-extend was touched < 2 h ago
 5. any reboot (systemctl reboot, dead-man, thermal guard, watchdog, panic) returns to UGOS;
    so does a short press of the power button IF step 06 finds a "Power Button" input (else:
    long press = hard off, then press once); a power-off stays off until someone presses it
 kernel  $(stat -L -c %s bzImage) bytes, initrd $(stat -L -c %s initrd) bytes
 cmdline $cmdline
EOF

state=$dir/pre-kexec-$(date +%Y%m%d-%H%M%S).txt
{
	date
	uname -a
	grep -E ' /volume[12] | /home ' /proc/mounts || true
	cat /proc/mdstat || true
	for lv in /dev/mapper/ug_*_pool*-volume1; do
		[[ -e $lv ]] && echo "$lv $(btrfs inspect-internal dump-super "$lv" 2>/dev/null | awk '$1 == "incompat_flags" {print $2}')"
	done
	docker ps -a --format '{{.Names}}\t{{.Status}}' 2>/dev/null || true
	systemctl show -p KExecWatchdogUSec -p RuntimeWatchdogUSec -p RebootWatchdogUSec 2>/dev/null || true
} >"$state" 2>&1 || true
echo " UGOS state recorded in $state (ugos-post-check.sh compares against it)"

set_kexec_wd() {
	busctl set-property "${mgr[@]}" KExecWatchdogUSec t "$1"
}
kwd_set=0
# Whatever ends this script before the jump: no kexec image stays loaded, and UGOS's
# KExecWatchdogUSec goes back to what it was.
cleanup() {
	if ((kwd_set)); then set_kexec_wd "$kwd_before" || true; fi
	if [[ $(cat /sys/kernel/kexec_loaded 2>/dev/null) == 1 ]]; then "$dir/kexec" -u || true; fi
}

echo "== loading the image"
if [[ $(cat /sys/kernel/kexec_loaded) == 1 ]]; then ./kexec -u || true; fi
./kexec -a -l ./bzImage --initrd=./initrd --command-line="$cmdline" || die "kexec -l failed"
trap cleanup EXIT
[[ $(cat /sys/kernel/kexec_loaded) == 1 ]] || die "kexec reported success but nothing is loaded"
echo " loaded"
if ((check_only)); then
	cleanup
	trap - EXIT
	echo "== --check: all checks passed, image loaded and unloaded again; nothing changed"
	exit 0
fi

if ((!yes)); then
	read -r -p "Type 'kexec' to shut UGOS down and boot the dry-run image: " answer
	[[ $answer == kexec ]] || die "not confirmed (image unloaded)"
fi

if [[ $kexec_wd != off ]]; then
	if set_kexec_wd $(($(span_secs "$kexec_wd") * 1000000)); then
		kwd_set=1
		echo " KExecWatchdogUSec=$(systemctl show -p KExecWatchdogUSec --value) for UGOS's shutdown (runtime only)"
	else
		echo " WARNING: could not set KExecWatchdogUSec; UGOS's shutdown runs unwatched" >&2
	fi
fi

echo "== systemctl kexec"
sync
# From here systemd owns the loaded image: the trap must not unload it as this script exits.
trap - EXIT
if ! systemctl kexec; then
	cleanup
	die "systemctl kexec failed; UGOS keeps running, kexec image unloaded"
fi
