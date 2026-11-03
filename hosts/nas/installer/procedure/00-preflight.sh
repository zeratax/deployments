#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR disable=SC2015
# 00 preflight: the image is in its safe resting state and has what the cutover needs, before
# anything is assembled. Read-only physical disks (plus a write self-test on a scsi_debug RAM
# disk), no md/dm devices, no LVM autoactivation, the expected disks, thermal guard and
# watchdog live, a writable it87 pwm channel (held, the thermal guard raises the fans instead of
# rebooting; it87 is only loaded here on a pristine, unheld image), the NAS's identity from UGOS
# (host keys in use by sshd, the sops recipient they derive, a test decryption, smbpasswd), EFI
# variables (05 installs the boot entry), the closure if copied.
# Re-runnable at any point: once a step has made devices writable, the guard knows them.
# (pass/warn/fail always return 0, so `cond && pass || fail` is a safe if/else: SC2015 off.)
# shellcheck source=lib-installer.sh
. "${BASH_SOURCE[0]%/*}/lib-installer.sh"
dr_init 00-preflight
pristine=1
[[ -s $DR_RW_ALLOW.ever ]] && pristine=0

dr_guard
[[ $(uname -n) == "$DR_HOSTNAME" ]] && pass "hostname $DR_HOSTNAME" || fail "hostname is $(uname -n), expected $DR_HOSTNAME"
info "kernel $(uname -r), cmdline: $(cat /proc/cmdline)"
product=$(cat /sys/class/dmi/id/product_name 2>/dev/null || true)
[[ $product == "$DR_PRODUCT" ]] && pass "DMI product '$product'" || warn "DMI product is '$product', expected '$DR_PRODUCT'"
rescue=0
if grep -qw 'installer.rescue=1' /proc/cmdline; then
	rescue=1
	warn "booted as the RESCUE entry from the ESP (no host keys, no smbpasswd: fine for a rollback); RUNBOOK, \"Rollback\""
fi

# --- the kernel really refuses writes, and nothing was written, assembled or activated --------
if ((pristine)); then
	selftest_ro
	[[ -e $DR_RUN/writes-baseline.txt ]] || write_counters >"$DR_RUN/writes-baseline.txt"
	md=$(find /sys/block -maxdepth 1 -name 'md*' -printf '%f ')
	[[ -z $md ]] && pass "no md arrays assembled" || fail "md arrays already assembled: $md"
	dm=$(dmsetup info -c --noheadings -o name 2>/dev/null | grep -v '^No devices found' || true)
	[[ -z $dm ]] && pass "no device-mapper devices" || fail "device-mapper devices exist: $dm"
else
	info "write allowlist in use (a later step ran): $(cut -d' ' -f1-4 "$DR_RW_ALLOW" | tr '\n' ';')"
fi
assert_no_writes
lvact=$(journalctl -b -q --no-pager -u 'lvm-activate-*' 2>/dev/null || true)
[[ -z $lvact ]] && pass "no LVM autoactivation unit has run this boot" || fail "LVM autoactivation ran: $lvact"
lvmconf() { lvmconfig --typeconfig full "$1" 2>/dev/null | cut -d= -f2-; }
[[ $(lvmconf global/event_activation) == 0 ]] && pass "lvm: event_activation=0" || fail "lvm: event_activation is not 0"
[[ $(lvmconf global/metadata_read_only) == 1 ]] && pass "lvm: metadata_read_only=1 (no LVM metadata is ever written)" ||
	fail "lvm: metadata_read_only is not 1"
[[ $(lvmconf activation/auto_activation_volume_list) =~ ^\[[[:space:]]*\]$ ]] &&
	pass "lvm: auto_activation_volume_list is empty" || fail "lvm: auto_activation_volume_list is not empty"
swaps=$(swapon --noheadings --show=NAME 2>/dev/null || true)
[[ -z $swaps ]] && pass "no swap active" || fail "swap active: $swaps"
if ((pristine)); then
	mounted=$(findmnt -rn -o SOURCE | grep -E '^/dev/(sd|nvme|md|dm-|mapper/)' || true)
	[[ -z $mounted ]] && pass "nothing from a disk is mounted" || fail "disk-backed mounts exist: $mounted"
fi

# --- the disks we expect, by-id (README) ------------------------------------------------------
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
		warn "optional disk missing: $id (step 03 cannot compare against restic)"
	fi
done
for id in "${DR_MD1_MEMBERS[@]}" "${DR_MD2_MEMBERS[@]}"; do
	[[ -b $(byid "$id") ]] && pass "md member present: $id" || fail "md member missing: $id"
done
while read -r d; do
	if [[ $known != *" /dev/$d "* ]]; then
		warn "unexpected disk /dev/$d ($(cat "/sys/block/$d/device/model" 2>/dev/null || true)): it stays read-only"
	fi
done < <(phys_disks)
sys=$(readlink -f "$(byid "$DR_SYSTEM_DISK")")
[[ $(blockdev --getsize64 "$sys" 2>/dev/null) == "$DR_SYSTEM_DISK_BYTES" ]] &&
	pass "system disk $sys: $DR_SYSTEM_DISK_BYTES bytes" || fail "system disk $sys is $(blockdev --getsize64 "$sys" 2>/dev/null) bytes, expected $DR_SYSTEM_DISK_BYTES"

# --- thermal guard and watchdog; the fans ----------------------------------------------------
check_thermal_watchdog
holds=("$DR_HOLD_DIR"/*)
if ! lsmod | grep '^it87 ' >/dev/null; then
	# Loading it is the one risky act here (the dry run's box survived it): only on a pristine,
	# unheld image, where a reset just means UGOS again.
	if ((!pristine || ${#holds[@]} > 0)); then
		info "it87 is not loaded, and this image is no longer pristine or is held: not loading it now"
	elif [[ $(modinfo -n it87 2>/dev/null) == */updates/it87.ko* ]]; then
		log ">>> loading it87 (frankcrawford, no options) NOW, as the dry run did. If the box resets, this is why. <<<"
		kmsg "00: loading it87"
		sync
		modprobe it87 2>"$DR_RUN/00-it87.txt" && pass "it87 loaded" ||
			warn "modprobe it87 failed ($(tail -1 "$DR_RUN/00-it87.txt"))"
	else
		warn "it87 resolves to '$(modinfo -n it87 2>/dev/null)', not the frankcrawford build: not loaded"
	fi
fi
fans=()
# shellcheck disable=SC2086 # the glob is meant to expand
for h in $DR_FAN_HWMON_GLOB; do
	for f in "$h"/fan[0-9]_input "$h"/pwm[0-9]; do fans+=("${f##*/}=$(cat "$f" 2>/dev/null)"); done
done
((${#fans[@]} > 0)) && info "fans: ${fans[*]}" || info "no it87 fan readings"
# Held (from 03 on), the thermal guard cools by driving the fans instead of rebooting.
pwm=$(fan_control) && pass "fan control: $pwm and ${pwm##*/}_enable are writable (the held image can raise the fans)" ||
	fail "no writable it87 pwmN/pwmN_enable pair: once held, nothing could raise the fans (03 refuses without it)"

# --- the NAS's identity, handed over by the launcher -------------------------------------------
sec=$DR_SECRETS
for type in ed25519 ecdsa rsa; do
	k=$sec/etc/ssh/ssh_host_${type}_key
	if [[ ! -s $k || ! -s $k.pub ]]; then
		if ((rescue)); then
			info "rescue boot: no $type host key from UGOS (sshd made a fresh one)"
		else
			fail "no $type host key from UGOS in $sec (did the launcher pack them?)"
		fi
		continue
	fi
	[[ $(stat -c '%a %u' "$k") == "600 0" ]] && pass "$type key from UGOS: 0600 root" || fail "$k is $(stat -c '%a %u' "$k")"
	pub=$(awk '{print $1, $2}' "$k.pub")
	grep -qxF "$pub" "$DR_HOSTKEYS_FILE" && pass "$type key is the NAS's ($(ssh-keygen -l -f "$k.pub" | awk '{print $2}'))" ||
		fail "$type key from UGOS is not the expected NAS key"
	cmp -s "$k" "/etc/ssh/ssh_host_${type}_key" && pass "sshd uses it (/etc/ssh/ssh_host_${type}_key)" ||
		fail "/etc/ssh/ssh_host_${type}_key is not UGOS's: clients will see a host key warning"
done
if [[ -s $sec/etc/ssh/ssh_host_ed25519_key.pub ]]; then
	recipient=$(ssh-to-age <"$sec/etc/ssh/ssh_host_ed25519_key.pub" 2>/dev/null || true)
	[[ $recipient == "$(cat "$DR_SOPS_RECIPIENT_FILE")" ]] && pass "the ed25519 key derives the sops recipient $recipient" ||
		fail "the ed25519 key derives '$recipient', .sops.yaml expects $(cat "$DR_SOPS_RECIPIENT_FILE")"
	if [[ -n $DR_SOPS_FILE ]]; then
		if SOPS_AGE_KEY=$(ssh-to-age -private-key -i "$sec/etc/ssh/ssh_host_ed25519_key" 2>/dev/null) \
			sops -d --extract "[\"$DR_SOPS_KEY\"]" "$DR_SOPS_FILE" >/dev/null 2>"$DR_RUN/00-sops.txt"; then
			pass "that key decrypts the NAS's secrets ($DR_SOPS_KEY): sops will work at the first boot"
		else
			fail "the host key cannot decrypt $DR_SOPS_FILE: $(tail -1 "$DR_RUN/00-sops.txt")"
		fi
	fi
fi
if [[ -s $sec/etc/samba/smbpasswd ]]; then
	[[ $(stat -c %a "$sec/etc/samba/smbpasswd") == 600 ]] && pass "smbpasswd from UGOS: $(grep -c '^[^#]' "$sec/etc/samba/smbpasswd") accounts, 0600" ||
		fail "$sec/etc/samba/smbpasswd is not 0600"
else
	warn "no smbpasswd from UGOS: the first boot cannot import the SMB passwords (smbpasswd -a by hand)"
fi

# --- EFI: 05's bootctl install writes the boot entry, the rollback restores the order ----------
if [[ -d /sys/firmware/efi/efivars ]] && efibootmgr -v >"$DR_RUN/00-efibootmgr.txt" 2>&1; then
	pass "EFI variables are available: $(grep -E '^Boot(Current|Order)' "$DR_RUN/00-efibootmgr.txt" | tr '\n' ' ')"
	sed 's/^/      /' "$DR_RUN/00-efibootmgr.txt" >&2
	if fw_ui_supported; then
		pass "the firmware offers BOOT_TO_FW_UI: 03 and the rollback's dd arm it against unplanned resets"
	else
		warn "the firmware offers no BOOT_TO_FW_UI: an unplanned reset between 03 and 05 would boot UGOS on cleared pools (RUNBOOK)"
	fi
	fw_ui_armed && warn "BOOT_TO_FW_UI is armed (an earlier step or rollback was cut short): the next reboot stops in the firmware setup"
else
	fail "no EFI variables after the kexec: 05 could not create the boot entry (the box would need someone at it to boot NixOS)"
fi

# --- the system to install, if it has been copied in already -----------------------------------
if nix-store --check-validity "$DR_NAS_TOPLEVEL" 2>/dev/null; then
	pass "the NixOS closure is here: $DR_NAS_TOPLEVEL"
else
	info "the NixOS closure ($DR_NAS_TOPLEVEL) is not here yet: push it from surface (RUNBOOK) before 05"
fi

# --- dead-man switches, hold ----------------------------------------------------------------
systemctl list-timers --all --no-pager "$DR_NAME-*" 2>&1 | sed 's/^/      /' >&2
[[ -e /run/$DR_NAME-alive ]] && pass "/run/$DR_NAME-alive exists" ||
	warn "/run/$DR_NAME-alive is missing: touch it now or the box reboots at the alive deadline"
holds=("$DR_HOLD_DIR"/*)
((${#holds[@]} == 0)) && info "no hold: a reboot returns to UGOS" || info "held: ${holds[*]##*/} (no automatic reboot)"

failed=$(systemctl --failed --plain --no-legend | awk '{print $1}' | tr '\n' ' ')
[[ -z ${failed// /} ]] && pass "no failed units" || warn "failed units: $failed"
info "memory: $(awk '/MemTotal|MemAvailable/ {printf "%s %d MiB  ", $1, $2/1024}' /proc/meminfo)"
