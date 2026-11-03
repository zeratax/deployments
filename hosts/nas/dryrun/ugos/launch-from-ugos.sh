#!/usr/bin/env bash
# launch-from-ugos.sh: boot a NAS kexec image (the dry run, or the installer as
# launch-installer-from-ugos.sh) from running UGOS via kexec. This copy is the @title@ one.
#
# Runs ON UGOS as root and needs no nix: besides UGOS's own systemctl/busctl/mdadm/btrfs,
# ssh-keygen and coreutils it only uses files from its own directory (bzImage, initrd, cmdline,
# a static kexec, a static cpio). Agents get root on UGOS only through docker:
#   docker run --rm -it --privileged --pid=host -v /:/host debian:12 \
#     chroot /host /volume2/tmp/nixos-migration/<tree>/<this script> --check
# (the installer's copy also runs on the installed NixOS, as root, for a rollback).
#
# It refuses while a restic job runs, between 03:00 and 05:30, unless md1 and md2 are complete
# and idle, and while a btrfs balance or scrub runs on a pool. It checks that this is the right
# box and the tree is intact, that systemd's bus answers, prints the plan, loads the image with
# `kexec -l` and runs `systemctl kexec`: a clean UGOS shutdown (containers stop, pools
# unmount, md stops), then the jump into the image.
#
# The installer's copy also hands the NAS's identity to the image, never through the nix
# store: the SSH host keys (/etc/ssh/ssh_host_{ed25519,ecdsa,rsa}_key{,.pub}; each private key
# must match its .pub and the .pub the expected NAS key) and /etc/samba/smbpasswd go into a
# cpio built in a fresh tmpfs directory under /dev/shm (mode 0700, files 0600), placed in
# front of the image's initrd for `kexec -l`, and deleted right after the load: the kernel
# keeps its own copy, and the image moves the files to /run/installer/secrets in its initrd.
#
# The hardware watchdog is NOT armed across the jump. KExecWatchdogUSec (set here, runtime
# only) covers UGOS's own shutdown, but UGOS's it87_wdt stops the timer at the kexec itself
# (watchdog_stop_on_reboot). The image arms it again from its initrd, seconds after its kernel
# starts. A hang in between needs a human at the power button (RUNBOOK).
#
# Usage: <this script> [--check] [--yes] [--alive SPAN] [--cap SPAN] [--kexec-watchdog SPAN|off]
#   --check           run every check and a kexec load/unload, then stop (changes nothing)
#   --yes             do not ask for confirmation
#   --alive SPAN      dead-man: reboot unless /run/@name@-alive exists SPAN after boot (default @aliveDefault@)
#   --cap SPAN        dead-man: hard cap after boot unless /run/@name@-extend is fresh (default @capDefault@)
#   --kexec-watchdog  KExecWatchdogUSec for UGOS's shutdown (default @kexecWatchdog@; "off" = leave it)
set -euo pipefail

dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
name='@name@'
title='@title@'
secrets='@secrets@'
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
		extra+=("$name.${1#--}=$2")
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
if [[ $secrets == 1 ]]; then
	[[ -x ./cpio ]] || die "./cpio is not executable"
	# "<type> <base64>" per line: the NAS host keys the image was built for.
	[[ -s ./hostkeys.expected ]] || die "./hostkeys.expected is missing"
fi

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
# Any restic process, the timers' or a transient unit's (restic-seed-*, restic-offsite-direct):
# nix's restic runs as .restic-wrapped.
if pgrep -x 'restic|\.restic-wrapped' >/dev/null; then die "a restic process is running: $(pgrep -ax 'restic|\.restic-wrapped' | head -3)"; fi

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

# The NAS's identity for the installer. Never a copy on disk: everything is built in a fresh
# tmpfs directory that only root can enter, and deleted once the kernel has its copy.
stage=''
drop_stage() {
	if [[ -n $stage && -d $stage ]]; then rm -rf -- "${stage:?}"; fi
	stage=''
}
initrd=./initrd
if [[ $secrets == 1 ]]; then
	echo "== packing the host keys and smbpasswd for the image (RAM only)"
	command -v ssh-keygen >/dev/null || die "ssh-keygen not found: cannot check the host keys"
	stage=$(umask 077 && mktemp -d /dev/shm/nas-installer-secrets.XXXXXX) || die "cannot create a directory in /dev/shm"
	trap drop_stage EXIT
	[[ $(stat -f -c %T "$stage") == tmpfs ]] || die "$stage is not on a tmpfs"
	[[ $(stat -c %a "$stage") == 700 ]] || die "$stage is not mode 0700"
	root=$stage/root/nas-cutover-secrets
	install -d -m 0700 "$root" "$root/etc" "$root/etc/ssh" "$root/etc/samba"
	for type in ed25519 ecdsa rsa; do
		key=/etc/ssh/ssh_host_${type}_key
		[[ -f $key && -s $key && -f $key.pub ]] || die "host key $key (or its .pub) is missing"
		pub=$(awk '{print $1, $2}' "$key.pub")
		[[ $(ssh-keygen -y -f "$key" 2>/dev/null | awk '{print $1, $2}') == "$pub" ]] ||
			die "$key does not match $key.pub"
		if ! grep -qxF "$pub" "$dir/hostkeys.expected"; then
			die "$key.pub is not the NAS host key the image was built for (known_hosts and the sops recipient depend on it)"
		fi
		install -m 0600 "$key" "$root/etc/ssh/"
		install -m 0644 "$key.pub" "$root/etc/ssh/"
		echo " $type: $(ssh-keygen -l -f "$key.pub" | awk '{print $2}')"
	done
	if [[ -f /etc/samba/smbpasswd ]]; then
		install -m 0600 /etc/samba/smbpasswd "$root/etc/samba/smbpasswd"
		echo " /etc/samba/smbpasswd: $(grep -c '^[^#]' /etc/samba/smbpasswd || true) accounts"
	else
		echo " WARNING: no /etc/samba/smbpasswd here (fine on NixOS): the first boot imports no SMB passwords" >&2
	fi
	# The uncompressed cpio goes first (like early microcode); the kernel unpacks every archive
	# of the concatenation into the initramfs. GNU cpio pads it to 512 bytes, so the compressed
	# initrd behind it starts aligned.
	(cd "$stage/root" && find nas-cutover-secrets | LC_ALL=C sort |
		"$dir/cpio" --quiet -o -H newc -R 0:0) >"$stage/secrets.cpio" || die "cpio failed"
	cat "$stage/secrets.cpio" "$dir/initrd" >"$stage/initrd" || die "cannot assemble the initrd in $stage"
	rm -rf -- "${stage:?}/root" "${stage:?}/secrets.cpio"
	initrd=$stage/initrd
	echo " initrd with the secrets in front: $initrd ($(stat -c %s "$initrd") bytes, deleted right after the load)"
fi

echo "== checking kexec support"
[[ -e /sys/kernel/kexec_loaded ]] || die "kernel has no kexec support"
[[ $(cat /proc/sys/kernel/kexec_load_disabled 2>/dev/null || echo 0) == 0 ]] || die "kexec_load_disabled is set"
need=$((($(stat -L -c %s "$initrd") + $(stat -L -c %s bzImage)) * 2 / 1024))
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
if [[ $secrets == 1 ]]; then
	identity="with the NAS's own SSH host keys (known_hosts stays valid) and the smbpasswd,"
	disks="every disk read-only until a step makes a named device writable"
else
	identity="with fresh SSH host keys,"
	disks="every disk read-only"
fi
cat <<EOP

== plan ($title)
 1. systemctl kexec: UGOS shuts down cleanly (containers stop, pools unmount, md arrays stop).
    $wd_desc at the kexec itself.
 2. the $title kernel boots straight from RAM (no firmware, no disk writes). Its initrd arms
    the hardware watchdog again (10 min) within seconds. A hang before that, from UGOS's last
    shutdown steps to the image's early boot, needs someone at the power button.
 3. the image comes up as nas-$name on 192.168.178.161 (static) $identity
    sshd for root over IPv4 from the LAN (CA certificate with principal jonaa, or surface's
    key); $disks
 4. ssh in and   touch /run/$name-alive   or it reboots into UGOS
    $alive after boot; hard cap $cap after boot, unless /run/$name-extend was touched < 2 h ago
 5. a reboot (systemctl reboot, dead-man, thermal guard, watchdog, panic) returns to UGOS while
    the pools are untouched; so does a short press of the power button IF the image sees a
    "Power Button" input (else: long press = hard off, then press once); a power-off stays off
 kernel  $(stat -L -c %s bzImage) bytes, initrd $(stat -L -c %s "$initrd") bytes
 cmdline $cmdline
EOP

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
# The containers' before-picture for the first boot on NixOS (CUTOVER-NOTES-services.md).
{
	echo "## docker ps -a (name, status, image)"
	docker ps -a --format '{{.Names}}\t{{.Status}}\t{{.Image}}' 2>/dev/null | sort || true
	echo "## docker volume ls"
	docker volume ls -q 2>/dev/null | sort || true
	echo "## docker network ls"
	docker network ls --format '{{.Name}}\t{{.Driver}}' 2>/dev/null | sort || true
} >"${state%.txt}-docker.txt" 2>&1 || true
echo " UGOS state recorded in $state (ugos-post-check.sh compares against it)"

set_kexec_wd() {
	busctl set-property "${mgr[@]}" KExecWatchdogUSec t "$1"
}
kwd_set=0
# Whatever ends this script before the jump: no kexec image stays loaded, UGOS's
# KExecWatchdogUSec goes back to what it was, and the secrets in /dev/shm are gone.
cleanup() {
	if ((kwd_set)); then set_kexec_wd "$kwd_before" || true; fi
	if [[ $(cat /sys/kernel/kexec_loaded 2>/dev/null) == 1 ]]; then "$dir/kexec" -u || true; fi
	drop_stage
}

echo "== loading the image"
if [[ $(cat /sys/kernel/kexec_loaded) == 1 ]]; then ./kexec -u || true; fi
trap cleanup EXIT
./kexec -a -l ./bzImage --initrd="$initrd" --command-line="$cmdline" || die "kexec -l failed"
# The kernel holds its own copy of the initrd now.
drop_stage
[[ $(cat /sys/kernel/kexec_loaded) == 1 ]] || die "kexec reported success but nothing is loaded"
echo " loaded"
if ((check_only)); then
	cleanup
	trap - EXIT
	echo "== --check: all checks passed, image loaded and unloaded again; nothing changed"
	exit 0
fi

if ((!yes)); then
	read -r -p "Type 'kexec' to shut UGOS down and boot the $title image: " answer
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
