#!/usr/bin/env bash
# launch-from-ugos.sh: boot the NAS dry-run image from running UGOS via kexec.
#
# Runs ON UGOS as root and needs no nix: besides UGOS's own systemctl/busctl/coreutils it
# only uses files from its own directory (bzImage, initrd, cmdline, a static kexec). Agents
# get root on UGOS only through docker:
#   docker run --rm -it --privileged --pid=host -v /:/host debian:12 \
#     chroot /host /volume2/tmp/nixos-migration/dryrun/launch-from-ugos.sh --check
#
# It refuses while a restic job or a btrfs scrub runs and between 03:00 and 05:30, checks that
# this is the right box and the tree is intact, prints the plan, loads the image with
# `kexec -l`, keeps the hardware watchdog armed through the handover (KExecWatchdogUSec,
# runtime only, gone at the next UGOS boot), then runs `systemctl kexec`: a clean UGOS
# shutdown (containers stop, pools unmount, md stops) followed by the jump into the image.
#
# Usage: launch-from-ugos.sh [--check] [--yes] [--alive SPAN] [--cap SPAN] [--kexec-watchdog SPAN|off]
#   --check           run every check and a kexec load/unload, then stop (changes nothing)
#   --yes             do not ask for confirmation
#   --alive SPAN      dead-man: reboot unless /run/dryrun-alive exists SPAN after boot (default 20min)
#   --cap SPAN        dead-man: hard cap after boot unless /run/dryrun-extend exists (default 4h)
#   --kexec-watchdog  watchdog timeout across the kexec (default @kexecWatchdog@; "off" = UGOS default, disarmed)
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
for v in /volume1 /volume2; do
	if mountpoint -q "$v" && btrfs scrub status "$v" 2>/dev/null | grep -Ei '^status:[[:space:]]+running|running for' >/dev/null; then
		die "a btrfs scrub is running on $v: 'btrfs scrub cancel $v' first ('btrfs scrub resume $v' after UGOS is back)"
	fi
done

echo "== checking kexec support"
[[ -e /sys/kernel/kexec_loaded ]] || die "kernel has no kexec support"
[[ $(cat /proc/sys/kernel/kexec_load_disabled 2>/dev/null || echo 0) == 0 ]] || die "kexec_load_disabled is set"
need=$((($(stat -L -c %s initrd) + $(stat -L -c %s bzImage)) * 2 / 1024))
avail=$(awk '/MemAvailable/ {print $2}' /proc/meminfo)
((avail > need)) || die "MemAvailable ${avail} kB is too low to stage the image (want > ${need} kB)"

cmdline="$(cat cmdline)${extra[*]:+ ${extra[*]}}"
wd_desc="armed for $kexec_wd across the handover (the IT87 resets the box into UGOS if the image never boots)"
[[ $kexec_wd == off ]] && wd_desc="disarmed by UGOS at shutdown (UGOS default); armed again only once the image's systemd runs"
cat <<EOF

== plan
 1. systemctl kexec: UGOS shuts down cleanly (containers stop, pools unmount, md arrays stop)
 2. the dry-run kernel boots straight from RAM (no firmware, no disk writes); hardware watchdog
    $wd_desc
 3. the image comes up as nas-dryrun on 192.168.178.161 (static) with sshd for root
    (CA certificate with principal jonaa, or surface's key); every disk is read-only
 4. ssh in and   touch /run/dryrun-alive   or it reboots into UGOS
    $alive after boot; hard cap $cap after boot unless /run/dryrun-extend exists
 5. any reboot (systemctl reboot, dead-man, thermal guard, watchdog, panic) returns to UGOS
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

echo "== loading the image"
if [[ $(cat /sys/kernel/kexec_loaded) == 1 ]]; then ./kexec -u || true; fi
./kexec -a -l ./bzImage --initrd=./initrd --command-line="$cmdline" || die "kexec -l failed"
[[ $(cat /sys/kernel/kexec_loaded) == 1 ]] || die "kexec reported success but nothing is loaded"
echo " loaded"
if ((check_only)); then
	./kexec -u
	echo "== --check: all checks passed, image loaded and unloaded again; nothing changed"
	exit 0
fi

if ((!yes)); then
	read -r -p "Type 'kexec' to shut UGOS down and boot the dry-run image: " answer
	if [[ $answer != kexec ]]; then
		./kexec -u
		die "not confirmed"
	fi
fi

set_kexec_wd() {
	busctl set-property org.freedesktop.systemd1 /org/freedesktop/systemd1 \
		org.freedesktop.systemd1.Manager KExecWatchdogUSec t "$1"
}
if [[ $kexec_wd != off ]]; then
	if set_kexec_wd $(($(span_secs "$kexec_wd") * 1000000)); then
		echo " KExecWatchdogUSec=$(systemctl show -p KExecWatchdogUSec --value) (runtime only)"
	else
		echo " WARNING: could not set KExecWatchdogUSec; the watchdog will be disarmed during the handover" >&2
	fi
fi

echo "== systemctl kexec"
sync
if ! systemctl kexec; then
	set_kexec_wd 0 || true
	./kexec -u || true
	die "systemctl kexec failed; UGOS keeps running, kexec image unloaded"
fi
