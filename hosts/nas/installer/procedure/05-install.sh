#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR disable=SC2015
# 05 install NixOS on the system NVMe: the target's own disko script (destroy, format, mount at
# /mnt; generated from hosts/nas/disko.nix by the pinned disko input), systemd-boot with the
# rescue installer as the preferred boot entry, UGOS's host keys into /mnt/etc/ssh, the smbpasswd
# staged for the first boot, then `nixos-install --system` of the closure copied in from
# surface. The step that ends UGOS: from here on the way back is the image of step 01
# (installer-rollback-to-ugos --restore-system-disk).
#
# Guards, all before the first write (`--check` runs them and stops):
#  - 01 passed (its second read of the source hashed like the stream), and --image-verified is
#    the hash verify-image.sh printed on surface with "VERIFIED" for the stored image;
#  - the target is the system NVMe and nothing else: the disko config names exactly that by-id,
#    the disko script mentions no other device, the device has the expected model, serial and
#    size, is no md member, PV, swap or mount, has no holders, is not the disk of any md member
#    or of the USB disk, and no other disk carries a disko partition label;
#  - the closure is the one this image was built for (the same flake revision), complete and
#    valid (nix-store --verify-path);
#  - this firmware takes EFI variable writes after the kexec (a scratch variable), for the boot
#    entry and the rescue preference;
#  - the installer tree on pool2 is this very installer (its SHA256SUMS, the same init=): its
#    kernel and initrd become the rescue entry (--no-rescue: none);
#  - --confirm-wipe names the system disk's by-id.
# Unbootable window: from the discard to systemd-boot with the rescue entry (disko and a copy,
# about a minute). From then on any reset boots the rescue installer, reachable over ssh.
#
# Usage:
#   installer-05-install --check [--system PATH] [--no-rescue]
#   installer-05-install --system PATH --image-verified RAW_SHA256 --confirm-wipe BY-ID [--allow-other-system] [--no-rescue]
# (pass/warn/fail always return 0, so `cond && pass || fail` is a safe if/else: SC2015 off.)
# shellcheck source=lib-installer.sh
. "${BASH_SOURCE[0]%/*}/lib-installer.sh"
dr_init 05-install
check=0 system=$DR_NAS_TOPLEVEL verified='' confirm_wipe='' other=0 rescue=1
while (($#)); do
	case $1 in
	--check) check=1 ;;
	--system | --image-verified | --confirm-wipe)
		[[ -n ${2:-} ]] || die "$1 needs a value"
		case $1 in
		--system) system=$2 ;;
		--image-verified) verified=$2 ;;
		--confirm-wipe) confirm_wipe=$2 ;;
		esac
		shift
		;;
	--allow-other-system) other=1 ;;
	--no-rescue) rescue=0 ;;
	*) die "unknown argument $1" ;;
	esac
	shift
done
require_pass 00-preflight
require_pass 01-image-system-disk
((check)) || require_pass 04-prepare-pools
dr_guard

# ---- the image: the rollback from here on ---------------------------------------------------
raw=$(raw_image_hash)
reread=$(awk '$2 == "reread" {print $1}' "$DR_RUN/01-system-disk.sha256" 2>/dev/null || true)
[[ -n $raw && $raw == "$reread" ]] && pass "01: the image hashes like a second read of the disk" ||
	die "01 has no consistent raw/reread hash: run installer-01-image-system-disk again"
if ((check)); then
	info "the real run needs --image-verified with the hash verify-image.sh prints on surface (its VERIFIED line)"
elif [[ $verified != "$raw" ]]; then
	die "--image-verified '$verified' is not 01's raw hash: verify the stored image on surface (verify-image.sh) and pass the hash of its VERIFIED line"
else
	pass "the stored image was verified on surface (raw $raw)"
fi

# ---- the system to install --------------------------------------------------------------------
if [[ $system != "$DR_NAS_TOPLEVEL" ]]; then
	((other)) || die "--system $system is not the NAS system this installer was built for ($DR_NAS_TOPLEVEL); --allow-other-system overrides"
	warn "installing $system instead of $DR_NAS_TOPLEVEL (--allow-other-system)"
fi
if nix-store --check-validity "$system" 2>/dev/null; then
	[[ -x $system/init && -x $system/bin/switch-to-configuration ]] && pass "$system is a NixOS system" || die "$system is no NixOS system"
	info "verifying the closure ($(nix-store -qR "$system" | wc -l) paths, $(nix path-info -Sh "$system" 2>/dev/null | awk '{print $2, $3}'))"
	if nix-store -qR "$system" | xargs -r nix-store --verify-path 2>"$DR_RUN/05-verify-path.txt"; then
		pass "every path of the closure verifies against its hash"
	else
		die "the closure is damaged: $(tail -3 "$DR_RUN/05-verify-path.txt" | tr '\n' ' '); copy it again"
	fi
else
	((check)) && fail "the closure $system is not here: push it from surface (RUNBOOK)" ||
		die "the closure $system is not here: push it from surface (RUNBOOK)"
fi

# ---- the target disk, and nothing else ---------------------------------------------------------
[[ $DR_DISKO_DEVICE == "$(byid "$DR_SYSTEM_DISK")" ]] && pass "the disko config's only disk is $DR_DISKO_DEVICE" ||
	die "the disko config names $DR_DISKO_DEVICE, not the system disk"
stray=$(sed 's/^[[:space:]]*#.*//' "$DR_DISKO_SCRIPT" | grep -oE '/dev/[A-Za-z0-9/._:+-]+' | sort -u |
	grep -vxE "/dev/null|/dev/zero|$(byid "$DR_SYSTEM_DISK")|/dev/disk/by-partlabel/disk-system-[A-Za-z0-9_-]+" || true)
[[ -z $stray ]] && pass "the disko script mentions no other device" || die "the disko script mentions other devices: $stray"
# Before anything, the script runs disko's disk-deactivate on that device: generic code that
# walks the device's lsblk tree (umount, swapoff, wipefs, mdadm --stop, vgremove ...). Pinned to
# the reviewed version: a new disko means a new review (it must only touch the given disk).
deact=$(grep -oE '/nix/store/[a-z0-9]{32}-disk-deactivate/disk-deactivate' "$DR_DISKO_SCRIPT" | sort -u)
[[ $(wc -l <<<"$deact") == 1 && -n $deact ]] || die "the disko script does not call exactly one disk-deactivate: '$deact'"
got=$(cd "${deact%/*}" && sha256sum -- * | sort -k2 | awk '{print $2 "=" $1}' | tr '\n' ' ')
[[ $got == "$DR_DISKO_DEACTIVATE " ]] && pass "disko's disk-deactivate is the reviewed one (${deact%/*})" ||
	die "disko's disk-deactivate changed (${deact%/*}: $got); review it and update DR_DISKO_DEACTIVATE (installer/default.nix)"
dev=$(readlink -f "$(byid "$DR_SYSTEM_DISK")")
[[ -b $dev ]] || die "the system disk $DR_SYSTEM_DISK is not there"
name=${dev##*/}
check_system_disk "$dev"
for p in "$dev" /dev/"$name"p*; do
	[[ -b $p ]] || continue
	h=(/sys/class/block/"${p##*/}"/holders/*)
	((${#h[@]} == 0)) || die "${p##*/} has holders: ${h[*]##*/}"
	t=$(blkid -p -o value -s TYPE "$p" 2>/dev/null || true)
	[[ $t == linux_raid_member || $t == LVM2_member ]] && die "$p is a $t"
	if [[ $t == btrfs && " $DR_POOL1_FSUUID $DR_POOL2_FSUUID " == *" $(blkid -p -o value -s UUID "$p") "* ]]; then die "$p carries a pool"; fi
	findmnt -S "$p" >/dev/null && [[ $(findmnt -n -o TARGET -S "$p") != /mnt* ]] && die "$p is mounted at $(findmnt -n -o TARGET -S "$p")"
	grep -qx -- "$p" <<<"$(swapon --noheadings --show=NAME)" && die "$p is in use as swap"
done
pass "nothing on $dev is in use (no holders, md, LVM, pool, mount or swap)"
for id in "${DR_MD1_MEMBERS[@]}" "${DR_MD2_MEMBERS[@]}" "${DR_DISKS_OPTIONAL[@]}"; do
	[[ -e $(byid "$id") ]] || continue
	m=$(readlink -f "$(byid "$id")")
	[[ -e /sys/class/block/${m##*/}/partition ]] && m=/dev/$(parent_of "${m##*/}")
	[[ $m != "$dev" ]] || die "$dev is the disk of $id"
done
pass "$dev holds no md member and is not the USB disk"
while read -r pname plabel pk; do
	[[ $plabel == disk-system-* ]] || continue
	[[ $pk == "$name" ]] || die "/dev/$pname on $pk carries the disko label $plabel: by-partlabel would point there"
done < <(lsblk -rno NAME,PARTLABEL,PKNAME)
pass "no other disk carries a disko partition label"
if [[ -d /sys/firmware/efi/efivars ]]; then
	nf=${#DR_FAILS[@]}
	efi_write_test
	if ((${#DR_FAILS[@]} > nf && !check)); then die "EFI variables cannot be written: bootctl could not create the boot entry"; fi
else
	[[ ${DR_FORCE:-0} == 1 ]] && warn "no EFI variables (DR_FORCE=1): the box only boots NixOS through the firmware's fallback path" ||
		die "no EFI variables: bootctl could not create the boot entry (DR_FORCE=1 if someone is at the box)"
fi
for type in ed25519 ecdsa rsa; do
	[[ -s $DR_SECRETS/etc/ssh/ssh_host_${type}_key ]] || die "no $type host key from UGOS: the NAS would lose its identity"
done
pass "UGOS's host keys are here"

# ---- the rescue installer: the tree on pool2 ---------------------------------------------------
tree=''
if ((rescue)); then
	if tree=$(rescue_tree); then
		need=$(($(stat -L -c %s "$tree/bzImage") + $(stat -L -c %s "$tree/initrd")))
		pass "rescue installer: $tree is this build ($((need >> 20)) MiB for the ESP)"
	elif ((check)) && ! state_ready; then
		tree=''
		info "pool2 is not mounted yet (before 03): the installer tree on it is checked by the real run"
	else
		tree=''
		msg="no installer tree of this build, complete by its SHA256SUMS, in $DR_TREE_KEEP or $DR_TREE_DIR: copy it (RUNBOOK), or --no-rescue"
		((check)) && fail "$msg" || die "$msg"
	fi
else
	warn "--no-rescue: a first boot that never gets healthy needs someone at the box"
fi

if ((check)); then
	info "--check: guards done; nothing was written to a disk"
	assert_no_writes
	exit 0
fi
((${#DR_FAILS[@]} == 0)) || die "not wiping: fix the failures above"
[[ $confirm_wipe == "$DR_SYSTEM_DISK" ]] || die "--confirm-wipe must be $DR_SYSTEM_DISK"

# A re-run: what an earlier 05 mounted or swapped on comes off first. Nothing on the disk may be
# in use under the discard.
while read -r sw; do
	[[ $sw == /mnt/* ]] || continue
	run swapoff "$sw" || die "cannot swapoff $sw"
done < <(swapon --noheadings --show=NAME)
if mountpoint -q /mnt; then run umount -R /mnt || die "cannot unmount /mnt (fuser -vm /mnt)"; fi
for p in "$dev" /dev/"$name"p*; do
	[[ -b $p ]] || continue
	if grep -qx -- "$p" <<<"$(swapon --noheadings --show=NAME)"; then die "$p is in use as swap"; fi
	if findmnt -S "$p" >/dev/null; then die "$p is still mounted at $(findmnt -n -o TARGET -S "$p")"; fi
done

# ---- point of no return for UGOS ---------------------------------------------------------------
assert_pools_rw
touch "$DR_RUN/05-started" # also in RAM, for a rollback while pool2 cannot be read
mark 05-started "disko + nixos-install of $system on $dev"
hold_set pools-modified "05 rewrites the system disk: the way back is installer-rollback-to-ugos --restore-system-disk"
# The tree out of /volume2/tmp (it ages out there): the rescue entry, and the launcher of a
# rollback after the first boot, come from it. The rollback moves it back.
if [[ -n $tree && $tree != "$DR_TREE_KEEP" ]]; then
	moved=$DR_STATE_DIR/05-moved.txt
	printf '%s\t%s\n' "$tree" "$DR_TREE_KEEP" >>"$moved"
	sync "$moved"
	run mv -T -- "$tree" "$DR_TREE_KEEP" || die "cannot move the installer tree to $DR_TREE_KEEP"
	sync -f "$DR_RECORDS_DIR"
	tree=$DR_TREE_KEEP
	pass "installer tree kept in $tree (root's, out of /volume2/tmp)"
fi
persist_logs
rw_allow disk "$DR_SYSTEM_DISK" "05: disko + nixos-install of $system"
# Clean slate: no stale filesystem signatures for disko's "only if empty" mkfs logic, and none of
# UGOS's secrets left behind in the new layout's free space (the image keeps them).
if run blkdiscard -f "$dev"; then
	pass "$dev discarded"
elif run blkdiscard -z -f "$dev"; then
	pass "$dev zeroed (no discard)"
else
	die "neither blkdiscard nor blkdiscard -z worked on $dev: disko's mkfs could find old signatures. The disk may be partly erased: run 05 again, or roll back with the image"
fi
start=$SECONDS
run "$DR_DISKO_SCRIPT" || die "disko failed: the system disk is half-written. Fix and run 05 again, or installer-rollback-to-ugos --restore-system-disk"
info "disko took $((SECONDS - start)) s"
udevadm settle
for mp in /mnt /mnt/boot /mnt/nix /mnt/var/log /mnt/swap; do
	src=$(findmnt -n -o SOURCE "$mp" | sed 's/\[.*//')
	[[ -n $src && $(parent_of "$(basename "$(readlink -f "$src")")") == "$name" ]] && pass "$mp is on $dev ($src)" ||
		die "$mp is not on $dev (${src:-not mounted})"
done
[[ $(findmnt -n -o FSTYPE /mnt) == btrfs && $(findmnt -n -o FSTYPE /mnt/boot) == vfat ]] && pass "/ btrfs, /boot vfat" ||
	die "unexpected filesystems: / $(findmnt -n -o FSTYPE /mnt), /boot $(findmnt -n -o FSTYPE /mnt/boot)"
# Freshly made, not something old that disko's mkfs left alone: an empty ESP, the btrfs label
# and exactly disko's subvolumes.
[[ -z $(find /mnt/boot -mindepth 1 -print -quit) ]] && pass "the ESP is freshly formatted (empty)" || die "the ESP is not empty: not a fresh filesystem"
label=$(btrfs filesystem label /mnt)
subvols=$(btrfs subvolume list /mnt | awk '{print $NF}' | sort | tr '\n' ' ')
[[ $label == nixos && $subvols == "@log @nix @root @swap " ]] && pass "btrfs label nixos, subvolumes $subvols" ||
	die "the root btrfs is label '$label' with subvolumes '$subvols': not the one disko just made"

# ---- systemd-boot, and the rescue installer as the preferred entry --------------------------------
# LoaderEntryPreferred, not LoaderEntryDefault: systemd-boot (>= 260) ranks a preferred entry above
# the default one, and NixOS writes its newest generation as `preferred` into loader.conf (boot
# counting). Only the one-shot entry ranks higher; the EFI variable beats loader.conf.
esp=/mnt/boot
run bootctl --esp-path="$esp" install || die "bootctl install failed: nothing on the box boots now. Run 05 again, or roll back with the image (someone at the box if it resets)"
pass "systemd-boot on the new ESP"
if [[ -n $tree ]]; then
	# Plain copies: the ESP is vfat with umask=0077 (root-only already), where a chmod to
	# anything else fails.
	mkdir -p "$esp/EFI/nas-installer" "$esp/loader/entries"
	for f in bzImage initrd; do
		cp -- "$tree/$f" "$esp/EFI/nas-installer/$f"
	done
	{
		echo "title NAS installer (rescue, RAM only, every disk read-only)"
		echo "linux /EFI/nas-installer/bzImage"
		echo "initrd /EFI/nas-installer/initrd"
		echo "options $(cat "$tree/cmdline") installer.rescue=1"
	} >"$esp/loader/entries/$DR_RESCUE_ENTRY"
	sync -f "$esp"
	for f in bzImage initrd; do
		[[ $(sha256sum <"$esp/EFI/nas-installer/$f" | cut -d' ' -f1) == "$(awk -v f="$f" '$2 == f {print $1}' "$tree/SHA256SUMS")" ]] ||
			die "the rescue $f on the ESP does not hash like the tree's"
	done
	if [[ -d /sys/firmware/efi/efivars ]]; then
		loader_var_set LoaderEntryPreferred "$DR_RESCUE_ENTRY" && pass "preferred boot entry: the rescue installer ($DR_RESCUE_ENTRY); a reset from here on boots it" ||
			die "could not make $DR_RESCUE_ENTRY the preferred boot entry (LoaderEntryPreferred is '$(loader_var LoaderEntryPreferred)')"
		# An unplanned reset now lands in the rescue installer, so no more stopping in the setup.
		fw_ui_disarm "05: the rescue installer is the preferred boot entry"
	else
		warn "no EFI variables (DR_FORCE=1): the rescue entry is there, but not preferred"
	fi
fi

install -d -m 0755 /mnt/etc /mnt/etc/ssh
for type in ed25519 ecdsa rsa; do
	install -m 0600 -o root -g root "$DR_SECRETS/etc/ssh/ssh_host_${type}_key" /mnt/etc/ssh/
	install -m 0644 -o root -g root "$DR_SECRETS/etc/ssh/ssh_host_${type}_key.pub" /mnt/etc/ssh/
done
pass "UGOS's host keys installed in /mnt/etc/ssh (0600)"
if [[ -s $DR_SECRETS/etc/samba/smbpasswd ]]; then
	install -d -m 0700 /mnt/var/lib/nas-cutover
	install -m 0600 -o root -g root "$DR_SECRETS/etc/samba/smbpasswd" /mnt/var/lib/nas-cutover/smbpasswd
	pass "smbpasswd staged for the first boot's import (/var/lib/nas-cutover/smbpasswd, 0600)"
else
	warn "no smbpasswd to stage: set the SMB passwords by hand after the boot (smbpasswd -a)"
fi

start=$SECONDS
rc=0
nixos-install --root /mnt --system "$system" --no-root-passwd --no-channel-copy >"$DR_RUN/05-nixos-install.log" 2>&1 || rc=$?
sed 's/^/      | /' "$DR_RUN/05-nixos-install.log" >&2
((rc == 0)) || die "nixos-install exited $rc (log above): run 05 again, or roll back"
info "nixos-install took $((SECONDS - start)) s"
# The activation in the chroot decrypts the sops secrets with the installed host key.
if grep -Eiq 'sops-install-secrets|failed to decrypt|cannot decrypt|no key could be found' "$DR_RUN/05-nixos-install.log" &&
	grep -Eiq 'error|failed' <(grep -Ei 'sops' "$DR_RUN/05-nixos-install.log"); then
	fail "sops reported errors during the activation (log above)"
else
	pass "activation in the chroot without sops errors"
fi
[[ $(readlink -f /mnt/nix/var/nix/profiles/system) == "$system" ]] && pass "system profile -> $system" ||
	fail "the system profile is $(readlink -f /mnt/nix/var/nix/profiles/system)"
if [[ -n $tree ]]; then
	[[ -s $esp/loader/entries/$DR_RESCUE_ENTRY ]] && { [[ ! -d /sys/firmware/efi/efivars || $(loader_var LoaderEntryPreferred) == "$DR_RESCUE_ENTRY" ]]; } &&
		pass "the rescue entry and its preference survived nixos-install's boot loader install" ||
		fail "the rescue entry or its preference is gone after nixos-install"
fi
((${#DR_FAILS[@]} == 0)) && mark 05-done "$system"
persist_logs
assert_no_writes
info "next: installer-06-verify-reboot"
