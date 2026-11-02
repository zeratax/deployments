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
check_thermal_watchdog

# --- dead-man switches ----------------------------------------------------------------------
systemctl list-timers --all --no-pager 'dryrun-*' 2>&1 | sed 's/^/      /' >&2
[[ -e /run/dryrun-alive ]] && pass "/run/dryrun-alive exists" ||
	warn "/run/dryrun-alive is missing: touch it now or the box reboots at the alive deadline"

failed=$(systemctl --failed --plain --no-legend | awk '{print $1}' | tr '\n' ' ')
[[ -z ${failed// /} ]] && pass "no failed units" || warn "failed units: $failed"
info "memory: $(awk '/MemTotal|MemAvailable/ {printf "%s %d MiB  ", $1, $2/1024}' /proc/meminfo)"
