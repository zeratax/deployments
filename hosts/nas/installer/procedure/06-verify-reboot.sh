#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR disable=SC2015
# 06 verify the installed system before the reboot, then reboot into it:
#  - the ESP: systemd-boot (and the fallback BOOTX64.EFI), loader.conf, exactly one NixOS entry
#    whose init is the installed system, its kernel and initrd present;
#  - /etc/fstab: stable names only; /, /nix, /var/log, /swap, /boot on the system NVMe (disko's
#    partition labels, unique on the box), the pools by filesystem UUID, the USB disk by label;
#  - the host keys in /mnt/etc/ssh (0600, UGOS's), the sops recipient they derive and a test
#    decryption with them; the staged smbpasswd;
#  - the EFI boot order: "Linux Boot Manager" first, on the new ESP;
#  - the rescue entry 05 made (this installer's kernel and initrd, hashed like the tree's) and
#    the preferred-entry variable pointing at it;
#  - the pools still as 04 left them (every share's nas-smb-guard accepts).
# Then NixOS becomes the one-shot entry: the first NixOS boot is the only one that does not fall
# back. If it never comes up (health gate failed, panic, watchdog), the next boot is the rescue
# installer, reachable over ssh. The preference stays until `nas-cutover-first-boot` passes on
# NixOS (cutover.nix): until then every reboot boots the rescue. Last, the logs to pool2,
# everything unmounted and stopped, BOOT_TO_FW_UI cleared, and `systemctl reboot`.
#
# Usage: installer-06-verify-reboot [--no-reboot]
# (pass/warn/fail always return 0, so `cond && pass || fail` is a safe if/else: SC2015 off.)
# shellcheck source=lib-installer.sh
. "${BASH_SOURCE[0]%/*}/lib-installer.sh"
dr_init 06-verify-reboot
reboot=1
while (($#)); do
	case $1 in
	--no-reboot) reboot=0 ;;
	*) die "unknown argument $1" ;;
	esac
	shift
done
require_pass 05-install
dr_guard
dev=$(readlink -f "$(byid "$DR_SYSTEM_DISK")")
name=${dev##*/}
on_system_disk() { # <device path>
	local r
	r=$(readlink -f "$1") || return 1
	[[ -b $r && $(parent_of "${r##*/}") == "$name" ]]
}
system=$(readlink -f /mnt/nix/var/nix/profiles/system)
[[ $system == "$DR_NAS_TOPLEVEL" ]] && pass "installed system: $system" || warn "installed system $system is not $DR_NAS_TOPLEVEL"

# ---- ESP ---------------------------------------------------------------------------------------
esp=/mnt/boot
mountpoint -q "$esp" && on_system_disk "$(findmnt -n -o SOURCE "$esp")" && pass "$esp is the new ESP" || die "$esp is not mounted from $dev"
for f in EFI/systemd/systemd-bootx64.efi EFI/BOOT/BOOTX64.EFI loader/loader.conf; do
	[[ -s $esp/$f ]] && pass "ESP: $f" || fail "ESP: $f missing"
done
entries=("$esp"/loader/entries/nixos-*.conf)
if ((${#entries[@]} == 1)); then
	entry=${entries[0]}
	pass "one NixOS boot entry: ${entry##*/} (boot counting: tries in the name)"
	grep -q "^options .*init=$system/init" "$entry" && pass "its init is the installed system" || fail "${entry##*/} does not boot $system"
	for k in linux initrd; do
		f=$(awk -v k="$k" '$1 == k {print $2}' "$entry")
		[[ -n $f && -s $esp$f ]] && pass "ESP: $k $f" || fail "ESP: $k '$f' missing"
	done
	# The entry id systemd-boot uses: the file name without the boot counter (+3, +2-1, ...).
	entry_id=$(basename "$entry" | sed -E 's/\+[0-9]+(-[0-9]+)?\.conf$/.conf/')
else
	fail "expected exactly one NixOS entry on the ESP, found ${#entries[@]}"
	entry_id=''
fi
info "loader.conf: $(tr '\n' ';' <"$esp/loader/loader.conf")"

# ---- fstab -------------------------------------------------------------------------------------
# /mnt/etc/fstab is a symlink into /etc/static: resolved inside /mnt (read from here, its
# absolute target would be this installer's own fstab).
fstab=$(chroot /mnt "$system/sw/bin/realpath" /etc/fstab) && fstab=/mnt$fstab || die "cannot resolve /etc/fstab inside /mnt"
[[ -s $fstab && ! -L $fstab ]] || die "no fstab at $fstab"
info "fstab: $fstab"
while read -r spec mp type _; do
	[[ -z $spec || $spec == \#* ]] && continue
	case $spec in
	/dev/disk/by-uuid/* | /dev/disk/by-partlabel/* | /dev/disk/by-label/* | /dev/disk/by-id/*) ;;
	/dev/*) fail "fstab: $mp is mounted from $spec, a kernel name that can change"; continue ;;
	*) continue ;; # tmpfs, swapfiles, ...
	esac
	case $mp in
	/ | /nix | /var/log | /swap | /boot)
		on_system_disk "$spec" && pass "fstab: $mp = $spec ($type) on the system NVMe" || fail "fstab: $mp = $spec does not resolve to the system NVMe"
		;;
	/volume1 | /home)
		[[ $spec == /dev/disk/by-uuid/$DR_POOL1_FSUUID ]] && pass "fstab: $mp = pool1 by UUID" || fail "fstab: $mp = $spec, expected pool1's UUID"
		;;
	/volume2)
		[[ $spec == /dev/disk/by-uuid/$DR_POOL2_FSUUID ]] && pass "fstab: $mp = pool2 by UUID" || fail "fstab: $mp = $spec, expected pool2's UUID"
		;;
	*) info "fstab: $mp = $spec" ;;
	esac
done <"$fstab"
for mp in / /nix /var/log /boot /volume1 /home /volume2; do
	awk -v m="$mp" '$2 == m' "$fstab" | grep -q . || fail "fstab has no entry for $mp"
done
dup=$(lsblk -rno PARTLABEL | grep '^disk-system-' | sort | uniq -d || true)
[[ -z $dup ]] && pass "the disko partition labels are unique on the box" || fail "duplicate partition labels: $dup"

# ---- identity ----------------------------------------------------------------------------------
for type in ed25519 ecdsa rsa; do
	k=/mnt/etc/ssh/ssh_host_${type}_key
	[[ $(stat -c '%a %u %g' "$k" 2>/dev/null) == "600 0 0" ]] && cmp -s "$k" "$DR_SECRETS/etc/ssh/ssh_host_${type}_key" &&
		cmp -s "$k.pub" "$DR_SECRETS/etc/ssh/ssh_host_${type}_key.pub" && pass "$k: UGOS's, 0600 root" || fail "$k is wrong or missing"
done
recipient=$(ssh-to-age </mnt/etc/ssh/ssh_host_ed25519_key.pub 2>/dev/null || true)
[[ $recipient == "$(cat "$DR_SOPS_RECIPIENT_FILE")" ]] && pass "the installed ed25519 key derives the sops recipient $recipient" ||
	fail "the installed ed25519 key derives '$recipient', .sops.yaml expects $(cat "$DR_SOPS_RECIPIENT_FILE")"
if [[ -n $DR_SOPS_FILE ]]; then
	if SOPS_AGE_KEY=$(ssh-to-age -private-key -i /mnt/etc/ssh/ssh_host_ed25519_key 2>/dev/null) \
		sops -d --extract "[\"$DR_SOPS_KEY\"]" "$DR_SOPS_FILE" >/dev/null 2>"$DR_RUN/06-sops.txt"; then
		pass "the installed key decrypts the NAS's secrets: sops-nix will work at the first boot"
	else
		fail "the installed key cannot decrypt $DR_SOPS_FILE: $(tail -1 "$DR_RUN/06-sops.txt")"
	fi
fi
if [[ -s $DR_SECRETS/etc/samba/smbpasswd ]]; then
	[[ $(stat -c '%a %u' /mnt/var/lib/nas-cutover/smbpasswd 2>/dev/null) == "600 0" ]] && pass "smbpasswd staged (0600)" ||
		fail "smbpasswd not staged at /mnt/var/lib/nas-cutover/smbpasswd"
fi

# ---- the pools as 04 left them -----------------------------------------------------------------
assert_pools_rw
while IFS=$'\t' read -r share cmd; do
	read -r -a argv <<<"$cmd"
	"${argv[@]}" 2>/dev/null && pass "nas-smb-guard accepts $share" || fail "nas-smb-guard refuses $share"
done <"$DR_SMB_GUARDS"

# ---- EFI boot order ------------------------------------------------------------------------------
esp_partuuid=$(blkid -p -o value -s PART_ENTRY_UUID "$(findmnt -n -o SOURCE "$esp")" 2>/dev/null | tr '[:upper:]' '[:lower:]')
if efibootmgr -v >"$DR_RUN/06-efibootmgr.txt" 2>&1; then
	sed 's/^/      /' "$DR_RUN/06-efibootmgr.txt" >&2
	first=$(sed -n 's/^BootOrder: *\([0-9A-Fa-f]\{4\}\).*/\1/p' "$DR_RUN/06-efibootmgr.txt")
	line=$(grep -i "^Boot$first" "$DR_RUN/06-efibootmgr.txt" || true)
	if [[ $line == *"Linux Boot Manager"* && ${line,,} == *"$esp_partuuid"* && ${line,,} == *'\efi\systemd\systemd-bootx64.efi'* ]]; then
		pass "BootOrder starts with Boot$first, Linux Boot Manager on the new ESP ($esp_partuuid)"
	else
		fail "BootOrder does not start with systemd-boot on the new ESP (first: ${line:-none}); the firmware would not boot NixOS"
	fi
else
	[[ ${DR_FORCE:-0} == 1 ]] && warn "no EFI variables (DR_FORCE=1): only the fallback BOOTX64.EFI can boot NixOS" ||
		fail "efibootmgr failed: $(head -1 "$DR_RUN/06-efibootmgr.txt")"
fi

# ---- the rescue entry (05) -----------------------------------------------------------------------
efi=0
[[ -d /sys/firmware/efi/efivars ]] && efi=1
conf=$esp/loader/entries/$DR_RESCUE_ENTRY
if [[ -s $conf ]]; then
	ok=1 how=" (present; no tree of this build left to hash them against)"
	tree=$(rescue_tree) || tree=''
	[[ -n $tree ]] && how=", hashed like the tree's"
	for f in bzImage initrd; do
		if [[ -n $tree ]]; then
			[[ $(sha256sum <"$esp/EFI/nas-installer/$f" | cut -d' ' -f1) == "$(awk -v f="$f" '$2 == f {print $1}' "$tree/SHA256SUMS")" ]] || ok=0
		else
			[[ -s $esp/EFI/nas-installer/$f ]] || ok=0
		fi
	done
	grep -q '^options .*installer\.rescue=1' "$conf" || ok=0
	((ok)) && pass "rescue entry $DR_RESCUE_ENTRY on the ESP: this installer's kernel and initrd$how" ||
		fail "the rescue entry's kernel or initrd is wrong or missing"
	if ((efi)); then
		[[ $(loader_var LoaderEntryPreferred) == "$DR_RESCUE_ENTRY" ]] && pass "preferred boot entry: the rescue installer" ||
			fail "the preferred boot entry is '$(loader_var LoaderEntryPreferred)', not the rescue entry"
	fi
else
	warn "no rescue entry on the ESP (05 --no-rescue): a first boot that never gets healthy needs someone at the box"
fi
info "ESP: $(($(stat -f -c '%a * %S' "$esp") >> 20)) MiB free (a NixOS generation takes ~60 MiB; --finalize after the first boot drops the rescue entry)"

# ---- logs to pool2, the one-shot, everything down, reboot ----------------------------------------
((${#DR_FAILS[@]} == 0)) || die "not rebooting: fix the failures above (or roll back: installer-rollback-to-ugos --restore-system-disk)"
if ((efi)) && [[ -n $entry_id ]]; then
	loader_var_set LoaderEntryOneShot "$entry_id" && pass "one-shot: $entry_id (only this first boot does not fall back to the rescue installer)" ||
		die "could not make $entry_id the one-shot entry (LoaderEntryOneShot is '$(loader_var LoaderEntryOneShot)')"
else
	warn "no EFI variables (DR_FORCE=1): no one-shot; the firmware's fallback path boots loader.conf's default"
fi
# A planned reboot never stops in the firmware setup (05 disarmed it already; --no-rescue did not).
fw_ui_disarm "06: the planned reboot into NixOS"
! fw_ui_armed || die "BOOT_TO_FW_UI is still armed: the reboot would stop in the firmware setup"
mark 06-rebooting "into $entry_id"
persist_logs
# A copy on the new system disk too, for the first-boot helper and the journal of the cutover.
install -d -m 0700 /mnt/var/log/nas-cutover/installer
cp -f "$DR_RUN"/*.log "$DR_RUN"/*.status /mnt/var/log/nas-cutover/installer/ 2>/dev/null || true
sync
run umount -R /mnt || die "cannot unmount /mnt"
for mp in /home /volume1 /volume2; do run umount "$mp" || die "cannot unmount $mp (fuser -vm $mp)"; done
for n in 1 2; do
	vg=DR_POOL${n}_VG
	run vgchange --config 'global { metadata_read_only = 1 }' --activate n "${!vg}" || warn "could not deactivate ${!vg}"
done
for n in 1 2; do [[ -e /sys/block/md$n ]] && { run mdadm --stop "$(md_dev "$n")" || warn "could not stop md$n"; }; done
assert_no_writes
if ((reboot)); then
	info "rebooting into NixOS ($entry_id). Then: ssh jonaa@${DR_ADDRESS%/*} (known_hosts stays valid), sudo nas-cutover-first-boot"
	sync
	systemctl --no-block reboot
else
	info "--no-reboot: everything is down; systemctl reboot when ready"
fi
