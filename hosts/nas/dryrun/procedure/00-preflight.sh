#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR disable=SC2015
# 00 preflight: prove the image is in its safe resting state before anything is assembled.
# Read-only physical disks (plus a write self-test on a scsi_debug RAM disk), no md/dm
# devices, no LVM autoactivation, expected disks present, thermal guard and watchdog live.
# (pass/warn/fail always return 0, so `cond && pass || fail` is a safe if/else: SC2015 off.)
# shellcheck source=lib.sh
. "${BASH_SOURCE[0]%/*}/lib.sh"
dr_init 00-preflight

# --- the one check everything else depends on ----------------------------------------------
assert_phys_ro
pass "every physical disk and partition is read-only: $(phys_devs | tr '\n' ' ')"

[[ $(uname -n) == "$DR_HOSTNAME" ]] && pass "hostname $DR_HOSTNAME" || fail "hostname is $(uname -n), expected $DR_HOSTNAME"
info "kernel $(uname -r), cmdline: $(cat /proc/cmdline)"
product=$(cat /sys/class/dmi/id/product_name 2>/dev/null || true)
[[ $product == "$DR_PRODUCT" ]] && pass "DMI product '$product'" || warn "DMI product is '$product', expected '$DR_PRODUCT'"

# --- the kernel really refuses writes: udev rule + EPERM, on a throwaway RAM disk ----------
selftest_ro() {
	local d dev='' out
	if ! modprobe scsi_debug dev_size_mb=16 num_parts=2 2>/dev/null; then
		warn "scsi_debug unavailable, skipped the write self-test"
		return 0
	fi
	udevadm settle
	for d in /sys/block/sd*; do
		if [[ $(cat "$d/device/model" 2>/dev/null) == scsi_debug* ]]; then dev=${d##*/}; fi
	done
	if [[ -z $dev ]]; then
		fail "scsi_debug loaded but no disk appeared"
	else
		for d in "$dev" "${dev}1"; do
			[[ $(blockdev --getro "/dev/$d") == 1 ]] && pass "udev rule made the new /dev/$d read-only" ||
				fail "new /dev/$d was NOT made read-only by the udev rule"
		done
		if out=$(dd if=/dev/zero of="/dev/${dev}1" bs=4096 count=1 oflag=direct conv=notrunc 2>&1); then
			fail "write to read-only /dev/${dev}1 succeeded"
		elif grep -q 'Operation not permitted' <<<"$out"; then
			pass "kernel refuses writes to a read-only partition (EPERM)"
		else
			fail "write to /dev/${dev}1 failed, but not with EPERM: $out"
		fi
	fi
	# udev re-probes the disk after the write attempt; let it finish, detach the disk, unload.
	udevadm settle
	if [[ -n $dev && -e /sys/block/$dev/device/delete ]]; then echo 1 >"/sys/block/$dev/device/delete"; fi
	udevadm settle
	for _ in 1 2 3 4 5; do
		modprobe -r scsi_debug 2>/dev/null && break
		sleep 1
	done
	if lsmod | grep '^scsi_debug ' >/dev/null; then warn "could not unload scsi_debug (harmless: a 16 MiB RAM disk)"; fi
	udevadm settle
}
selftest_ro

# --- nothing has been written, assembled or activated ---------------------------------------
write_counters >"$DR_RUN/writes-baseline.txt"
assert_no_writes

md=$(find /sys/block -maxdepth 1 -name 'md*' -printf '%f ')
[[ -z $md ]] && pass "no md arrays assembled" || fail "md arrays already assembled: $md"
dm=$(dmsetup info -c --noheadings -o name 2>/dev/null | grep -v '^No devices found' || true)
[[ -z $dm ]] && pass "no device-mapper devices" || fail "device-mapper devices exist: $dm"
lvact=$(journalctl -b -q --no-pager -u 'lvm-activate-*' 2>/dev/null || true)
[[ -z $lvact ]] && pass "no LVM autoactivation unit has run this boot" || fail "LVM autoactivation ran: $lvact"

lvmconf() { lvmconfig --typeconfig full "$1" 2>/dev/null | cut -d= -f2-; }
[[ $(lvmconf global/event_activation) == 0 ]] && pass "lvm: event_activation=0" || fail "lvm: event_activation is not 0"
[[ $(lvmconf global/metadata_read_only) == 1 ]] && pass "lvm: metadata_read_only=1" || fail "lvm: metadata_read_only is not 1"
[[ $(lvmconf activation/auto_activation_volume_list) =~ ^\[[[:space:]]*\]$ ]] &&
	pass "lvm: auto_activation_volume_list is empty" || fail "lvm: auto_activation_volume_list is not empty"
rovl=$(lvmconf activation/read_only_volume_list)
[[ $rovl == *"$DR_POOL1_VG"* && $rovl == *"$DR_POOL2_VG"* ]] &&
	pass "lvm: both VGs are in read_only_volume_list" || fail "lvm: read_only_volume_list is $rovl"

swaps=$(swapon --noheadings --show=NAME 2>/dev/null || true)
[[ -z $swaps ]] && pass "no swap active" || fail "swap active: $swaps"
mounted=$(findmnt -rn -o SOURCE | grep -E '^/dev/(sd|nvme|md|dm-|mapper/)' || true)
[[ -z $mounted ]] && pass "nothing from a disk is mounted" || fail "disk-backed mounts exist: $mounted"

# --- the disks we expect, by-id (README) ----------------------------------------------------
known=" "
for id in "${DR_DISKS[@]}"; do
	if [[ -e $(byid "$id") ]]; then
		pass "present: $id -> $(readlink -f "$(byid "$id")")"
		known+="$(readlink -f "$(byid "$id")") "
	else
		fail "missing disk: $id"
	fi
done
for id in "${DR_DISKS_OPTIONAL[@]}"; do
	if [[ -e $(byid "$id") ]]; then
		pass "present: $id -> $(readlink -f "$(byid "$id")")"
		known+="$(readlink -f "$(byid "$id")") "
	else
		warn "optional disk missing: $id (step 05 cannot compare against restic)"
	fi
done
for id in "${DR_MD1_MEMBERS[@]}" "${DR_MD2_MEMBERS[@]}"; do
	[[ -b $(byid "$id") ]] && pass "md member present: $id" || fail "md member missing: $id"
done
while read -r d; do
	if [[ $known != *" /dev/$d "* ]]; then
		warn "unexpected disk /dev/$d ($(cat "/sys/block/$d/device/model" 2>/dev/null || true))"
	fi
done < <(phys_disks)

# --- thermal guard and watchdog -------------------------------------------------------------
systemctl is-active --quiet dryrun-thermal-guard.service && pass "thermal guard running" ||
	fail "thermal guard is not running"
if [[ -r $DR_THERMAL_STATE ]]; then
	sed 's/^/      /' "$DR_THERMAL_STATE" >&2
	age=$(($(date +%s) - $(stat -c %Y "$DR_THERMAL_STATE")))
	((age < 3 * DR_THERMAL_INTERVAL + 10)) && pass "thermal guard sampled ${age}s ago" ||
		fail "thermal guard state is ${age}s old"
	for id in "${DR_MD1_MEMBERS[@]}"; do
		disk=$(readlink -f "$(byid "${id%-part*}")")
		grep -q "^hdd ${disk##*/} " "$DR_THERMAL_STATE" && pass "thermal guard reads ${disk##*/} ($id)" ||
			fail "thermal guard has no temperature for ${disk##*/} ($id), it would not notice it overheating"
	done
else
	fail "no thermal guard state yet ($DR_THERMAL_STATE)"
fi

wd=/sys/class/watchdog/watchdog0
if [[ -e $wd ]]; then
	ident=$(cat "$wd/identity")
	[[ $ident == "$DR_WATCHDOG_IDENTITY" ]] && pass "watchdog0 is '$ident'" ||
		fail "watchdog0 is '$ident', expected '$DR_WATCHDOG_IDENTITY'"
	[[ $(cat "$wd/state") == active ]] && pass "watchdog0 active, timeout $(cat "$wd/timeout")s" ||
		fail "watchdog0 is not active"
	last=$(systemctl show -p WatchdogLastPingTimestampMonotonic --value)
	now=$(($(cut -d' ' -f1 /proc/uptime | tr -d .) * 10000))
	info "systemd: WatchdogDevice=$(systemctl show -p WatchdogDevice --value)" \
		"RuntimeWatchdogUSec=$(systemctl show -p RuntimeWatchdogUSec --value)"
	if [[ $last =~ ^[0-9]+$ ]] && ((last > 0 && now - last < 15 * 60 * 1000000)); then
		pass "systemd pinged the watchdog $(((now - last) / 1000000))s ago"
	else
		fail "systemd has not pinged the watchdog recently (last=$last)"
	fi
else
	fail "no /dev/watchdog0: a hang would not reset the box"
fi
lsmod | grep '^iTCO_wdt ' >/dev/null && fail "iTCO_wdt is loaded (should be blacklisted)" || pass "iTCO_wdt not loaded"

# --- dead-man switches ----------------------------------------------------------------------
systemctl list-timers --all --no-pager 'dryrun-*' 2>&1 | sed 's/^/      /' >&2
[[ -e /run/dryrun-alive ]] && pass "/run/dryrun-alive exists" ||
	warn "/run/dryrun-alive is missing: touch it now or the box reboots at the alive deadline"

failed=$(systemctl --failed --plain --no-legend | awk '{print $1}' | tr '\n' ' ')
[[ -z ${failed// /} ]] && pass "no failed units" || warn "failed units: $failed"
info "memory: $(awk '/MemTotal|MemAvailable/ {printf "%s %d MiB  ", $1, $2/1024}' /proc/meminfo)"
