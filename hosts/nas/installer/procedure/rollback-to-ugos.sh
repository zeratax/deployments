#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR disable=SC2015
# rollback-to-ugos: undo the cutover from inside the installer, as far as it got, so that the
# next reboot boots UGOS on pools as UGOS left them. Idempotent; it goes by what it finds (the
# markers and records on pool2, the superblock flags, disko's partitions on the system disk),
# so it can be run again after a failure. Held from start to end. In this order:
#  1. the pools (only while a UGACL bit is cleared): 04's chmod and chown undone from their
#     records (a record 04 listed that is gone is a FAIL), share roots/libraries/homes back to
#     their recorded owner and mode, the renamed ~/.config/systemd/user and
#     ~/.local/share/systemd/timers back (copies NixOS made in the meantime go to *.nixos-<date>),
#     Paperless/consume's ACL back from its getfacl record, the installer tree back to
#     /volume2/tmp, docker's metadata from 04's tar if NixOS's docker ran (06 rebooted into
#     NixOS). A revert that fails stops the rollback here, before the flags (fix it and run again;
#     DR_FORCE=1 goes on). Records and state are moved aside, so a later cutover starts afresh.
#     Then unmounted and `ugreen-btrfstune --ugacl 1`, pool2 first: the flags must be the old
#     ones plus bit 62, and every superblock copy (flags and UGREEN's 8-byte tail) must read as 02
#     recorded it before the cutover, or it is a FAIL and the hold stays. Not undone: pool1's
#     disabled quotas (UGOS can enable them again; that needs a rescan);
#  2. the system disk (once 05 started, or with --restore-system-disk): the image of step 01
#     comes on stdin as zstd (decrypted on surface, the age identity never leaves it), is
#     written back with O_DIRECT and must hash like 01's raw stream, while writing and in a
#     second read; then sgdisk -v. UGOS's partition GUIDs come back with it, so its EFI entry
#     works again. Checked first: the target is the system NVMe by model, serial and size.
#     Unbootable while it writes (~15 min), so BOOT_TO_FW_UI is armed: a reset stops in the
#     firmware setup (someone at the box, RUNBOOK);
#  3. EFI: the "Linux Boot Manager" entries 05 added are deleted, the boot order recorded by 00
#     is restored, systemd-boot's preferred/default/one-shot variables are cleared;
#  4. LVs off, md stopped, the write allowlist emptied, the hold and BOOT_TO_FW_UI cleared: a
#     reboot boots UGOS.
# Pools first: a rollback cut short leaves NixOS (or nothing bootable) on pools with the bit,
# which NixOS cannot mount and boots past, never UGOS on cleared pools. Run again in the same
# boot, it checks against what its first run cached in RAM (01's hash, 00's boot order, 02's
# superblocks): the state is gone by then.
#
# Usage, from surface (the image streams in; see the RUNBOOK):
#   age -d -i ~/.config/sops/age/keys.txt <image>.img.zst.age | ssh root@<nas> \
#     installer-rollback-to-ugos --restore-system-disk --raw-sha256 <raw> --confirm rollback
# or, before 05 (the system disk untouched):
#   installer-rollback-to-ugos --confirm rollback
# In a fresh installer boot (e.g. kexec'd from NixOS, or the rescue entry): installer-00-preflight,
# then installer-02-assemble --for-rollback, then this.
# (pass/warn/fail always return 0, so `cond && pass || fail` is a safe if/else: SC2015 off.)
# shellcheck source=lib-installer.sh
. "${BASH_SOURCE[0]%/*}/lib-installer.sh"
dr_init rollback-to-ugos
restore=0 raw_sha='' confirm_word='' any_image=0
while (($#)); do
	case $1 in
	--restore-system-disk) restore=1 ;;
	--raw-sha256 | --confirm)
		[[ -n ${2:-} ]] || die "$1 needs a value"
		if [[ $1 == --confirm ]]; then confirm_word=$2; else raw_sha=$2; fi
		shift
		;;
	--any-image) any_image=1 ;;
	*) die "unknown argument $1" ;;
	esac
	shift
done
dr_guard
[[ $confirm_word == rollback ]] || die "pass --confirm rollback"
for n in 1 2; do
	[[ -b $(lv_dev "$n") ]] || die "$(lv_dev "$n") is not active: run installer-02-assemble (--for-rollback in a fresh boot) first"
done
dev=$(readlink -f "$(byid "$DR_SYSTEM_DISK")")
info "pool1 $(sb_flags "$(lv_dev 1)"), pool2 $(sb_flags "$(lv_dev 2)")"
cleared=()
for n in 2 1; do has_ugacl "$(lv_dev "$n")" || cleared+=("$n"); done

# ---- what is to be undone ------------------------------------------------------------------------
# The state lives on pool2, readable only while its bit is cleared; read what the later parts
# need now, the pools part moves it aside.
if ! has_ugacl "$(lv_dev 2)"; then mount_pool 2 /volume2 rw subvolid=5; fi
state=''
if state_ready && [[ -d $DR_STATE_DIR ]]; then
	state=$DR_STATE_DIR
	info "cutover state on pool2: $(find "$state" -maxdepth 1 -type f -printf '%f ' | tr -s ' ')"
fi
# The reference data, cached in RAM by the first run of this boot: a run after that, with the
# state moved aside and pool2 flagged again, must still check against 01's image, 00's boot
# order and 02's superblocks, not against whatever this boot shows.
ref=$DR_RUN/rollback-ref
install -d -m 0700 "$ref"
if [[ -s $ref/known-raw ]]; then
	known=$(cat "$ref/known-raw")
else
	known=$(raw_image_hash)
	[[ -z $known && -n $state && -e $state/01-system-disk.sha256 ]] && known=$(awk '$2 == "raw" {print $1}' "$state/01-system-disk.sha256")
	if [[ -n $known ]]; then printf '%s\n' "$known" >"$ref/known-raw"; fi
fi
order_rec=$ref/00-efibootmgr.txt
if [[ ! -s $order_rec ]]; then
	for f in ${state:+"$state/00-efibootmgr.txt"} "$DR_RUN/00-efibootmgr.txt"; do
		if [[ -s $f ]]; then
			cp -f "$f" "$order_rec"
			break
		fi
	done
fi
[[ -s $order_rec ]] || order_rec=''
# Superblocks as UGOS left them: 02's first record (pool2), or this boot's 02 if it ran before 03;
# never a record of cleared pools. Without either, the values measured on the box (README).
ugacl_record() { # <file>: every copy in it carries the UGACL bit
	local p off flags tail
	[[ -s $1 ]] || return 1
	while read -r p off flags tail; do
		[[ $flags =~ ^0x[0-9a-fA-F]+$ ]] && ((flags & UGACL_BIT)) || return 1
	done <"$1"
}
sb_ref=$ref/superblock-copies.txt
if [[ ! -s $sb_ref ]]; then
	for f in ${state:+"$state/02/02-superblock-copies.txt"} "$DR_RUN/02-superblock-copies.txt"; do
		if ugacl_record "$f"; then
			cp -f "$f" "$sb_ref"
			break
		fi
	done
fi
if [[ ! -s $sb_ref ]]; then
	for n in 1 2; do
		while read -r off _; do printf 'pool%s %s %s %s\n' "$n" "$off" "$DR_FLAGS_UGACL" "$DR_UGACL_TAIL"; done < <(sb_copies "$(lv_dev "$n")")
	done >"$sb_ref"
	warn "no superblock record from before 03: checking against the values measured on the box ($DR_FLAGS_UGACL, $DR_UGACL_TAIL)"
fi
sb_as_recorded() { # <n>: every superblock copy of pool <n> reads what $sb_ref says
	local n=$1 off flags tail want ok=1
	while read -r off flags tail; do
		want=$(awk -v p="pool$n" -v o="$off" '$1 == p && $2 == o { $1 = ""; $2 = ""; sub(/^ +/, ""); print }' "$sb_ref")
		[[ "$flags $tail" == "$want" ]] && continue
		fail "pool$n superblock copy at $off reads $flags '$tail'; before the cutover: '${want:-no record}'"
		ok=0
	done < <(sb_copies "$(lv_dev "$n")")
	((ok)) && pass "pool$n: every superblock copy is as before the cutover ($(awk -v p="pool$n" '$1 == p' "$sb_ref" | wc -l) copies)"
	return 0
}
sys_changed=0 why=()
[[ -n $state && -e $state/05-started ]] && why+=("05-started on pool2")
[[ -e $DR_RUN/05-started ]] && why+=("05 ran in this boot")
system_disk_touched && why+=("the system disk carries disko's partitions")
if ((${#why[@]})); then
	sys_changed=1
	info "the system disk was rewritten: ${why[*]}"
fi
if ((sys_changed && !restore)); then
	die "05 rewrote the system disk: UGOS only comes back with --restore-system-disk (the image of 01 on stdin)"
fi
if ((restore)); then
	[[ ! -t 0 ]] || die "the image must come on stdin (zstd, decrypted on surface), not from a terminal"
	[[ $raw_sha =~ ^[0-9a-f]{64}$ ]] || die "--raw-sha256 needs the image's raw hash (the 'raw' line of its .sha256)"
	if [[ -n $known && $known != "$raw_sha" ]]; then
		((any_image)) || die "--raw-sha256 is not the image step 01 took ($known); --any-image restores another one"
		warn "restoring an image other than 01's ($known)"
	fi
	((sys_changed)) || warn "nothing says 05 touched the system disk; restoring it anyway (--restore-system-disk)"
fi
if ((${#cleared[@]} || sys_changed || restore)); then
	hold_set pools-modified "rollback under way: a reboot before it ends would not boot UGOS on its pools"
fi

# ---- 1. the pools ------------------------------------------------------------------------------
# A five-digit numeric mode: GNU chmod keeps a directory's setuid/setgid bits for shorter
# numeric modes, and a recorded mode without them must clear them.
exact_mode() { printf '0%04d' "$((10#$1))"; }
ts=$(date +%Y%m%d-%H%M%S)
aside=$DR_RECORDS_DIR/rolled-back-$ts
put_aside() { # <path>...: into this rollback's directory next to the records
	install -d -m 0700 "$aside"
	mv -- "$@" "$aside/"
}
if ((${#cleared[@]})); then
	nf=${#DR_FAILS[@]}
	if ! has_ugacl "$(lv_dev 1)"; then
		mount_pool 1 /volume1 rw subvolid=5
		mount_pool 1 /home rw subvol=@home
	fi
	if [[ -n $state && -e $state/04-records.txt ]]; then
		while read -r f; do
			[[ -e $DR_RECORDS_DIR/$f ]] || fail "record $DR_RECORDS_DIR/$f is gone: what it recorded cannot be undone"
		done <"$state/04-records.txt"
	elif [[ -n $state && -e $state/04-done ]]; then
		fail "04 finished but its list of records ($state/04-records.txt) is gone: owners and modes cannot be checked for completeness"
	fi
	for rec in "$DR_RECORDS_DIR"/modes-before-*.modes0; do
		label=$(sed -n '1s/^# \(.*\): modes before.*/\1/p' "${rec%.modes0}.txt" 2>/dev/null || true)
		n=0 nbad=0
		while IFS= read -r -d '' m && IFS= read -r -d '' p; do
			[[ -e $p && ! -L $p ]] || continue
			if chmod "$(exact_mode "$m")" "$p"; then n=$((n + 1)); else nbad=$((nbad + 1)); fi
		done <"$rec"
		if ((nbad)); then
			fail "$label: chmod failed for $nbad entries (the record stays, run again)"
		else
			pass "modes of $n entries back ($label)"
			put_aside "${rec%.modes0}".*
		fi
	done
	for rec in "$DR_RECORDS_DIR"/ownership-before-*.paths0; do
		label=$(sed -n '1s/^# \(.*\): root:root before.*/\1/p' "${rec%.paths0}.txt" 2>/dev/null || true)
		rc=0
		n=$(while IFS= read -r -d '' p; do if [[ -e $p || -L $p ]]; then printf '%s\0' "$p"; fi; done <"$rec" |
			xargs -0 -r chown --no-dereference --verbose 0:0 2>"$DR_RUN/rollback-chown.err" | wc -l) || rc=$?
		if ((rc)); then
			fail "$label: chown back to root:root failed for some entries ($(tail -1 "$DR_RUN/rollback-chown.err")); the record stays, run again"
		else
			pass "$n entries root:root again ($label)"
			put_aside "${rec%.paths0}".*
		fi
	done
	if [[ -n $state && -e $state/04-roots-before.txt ]]; then
		n=0 nbad=0
		while read -r m u g p; do
			[[ -e $p ]] || continue
			if chown -h "$u:$g" "$p" && chmod "$(exact_mode "$m")" "$p"; then n=$((n + 1)); else nbad=$((nbad + 1)); fi
		done <"$state/04-roots-before.txt"
		((nbad == 0)) && pass "$n roots back to their recorded owner and mode" || fail "$nbad roots could not be put back"
	fi
	acl=$DR_RECORDS_DIR/consume-acl-before.txt
	if [[ -e $acl ]]; then
		# First no extended ACL at all, then exactly the recorded one (a default ACL included).
		if run setfacl -b -k "$DR_CONSUME_DIR" && run setfacl --restore="$acl"; then
			pass "Paperless/consume's ACL back as 04 found it"
			put_aside "$acl"
		else
			fail "setfacl --restore=$acl failed (the record stays, run again)"
		fi
	fi
	for f in 05-moved.txt 04-moved.txt; do
		[[ -n $state && -e $state/$f ]] || continue
		while IFS=$'\t' read -r from to; do
			if [[ ! -e $to ]]; then
				[[ -e $from ]] && info "$from is in place ($to is not there)"
				continue
			fi
			if [[ ! -d $(dirname "$from") ]]; then
				info "$(dirname "$from") is gone: $to stays (moved aside below)"
				continue
			fi
			if [[ -e $from ]]; then
				run mv -T -- "$from" "$from.nixos-$ts" && info "what NixOS made at $from is now $from.nixos-$ts" ||
					{
						fail "cannot move $from aside"
						continue
					}
			fi
			run mv -T -- "$to" "$from" && pass "moved $to back to $from" || fail "could not move $to back"
		done < <(tac "$state/$f")
	done
	if [[ -n $state && -e $state/04-docker-meta.txt ]]; then
		read -r tar sum <"$state/04-docker-meta.txt"
		if [[ -e $state/06-rebooting ]]; then
			if [[ -e $tar && $(sha256sum <"$tar" | cut -d' ' -f1) == "$sum" ]]; then
				run tar -C "$DR_DOCKER_DATA_ROOT" -xpf "$tar" && pass "docker metadata back as UGOS's docker left it ($tar)" ||
					fail "restoring $tar failed"
			else
				fail "$tar is missing or does not hash as recorded: docker's metadata stays NixOS's"
			fi
		else
			info "NixOS never booted: docker's metadata is as UGOS left it ($tar kept)"
		fi
	fi
	if ((${#DR_FAILS[@]} > nf)); then
		[[ ${DR_FORCE:-0} == 1 ]] || die "the pools are not as UGOS left them yet (above): fix it and run the rollback again; the hold stays (DR_FORCE=1 sets the UGACL bit anyway)"
		warn "DR_FORCE=1: setting the UGACL bit although the pools are not fully reverted"
	fi
	if [[ -n $state ]]; then
		persist_logs
		[[ -e $DR_TREE_KEEP ]] && put_aside "$DR_TREE_KEEP"
		install -d -m 0700 "$aside"
		mv -T -- "$state" "$aside/${state##*/}"
		sync -f "$DR_RECORDS_DIR"
		pass "cutover state and records moved aside: $aside"
	fi
	for mp in /home /volume1 /volume2; do
		if mountpoint -q "$mp"; then run umount "$mp" || die "cannot unmount $mp (fuser -vm $mp)"; fi
	done
	for n in 2 1; do
		lv=$(lv_dev "$n")
		if ! has_ugacl "$lv"; then
			before=$(flags_of "$lv")
			run ugreen-btrfstune --ugacl 1 "$lv" || die "ugreen-btrfstune --ugacl 1 on pool$n failed"
			after=$(flags_of "$lv")
			((after == (before | UGACL_BIT))) && pass "pool$n incompat_flags $(hexflags "$after"): the UGACL bit is back, nothing else changed" ||
				die "pool$n incompat_flags $(hexflags "$after") after btrfstune, expected $(hexflags "$((before | UGACL_BIT))")"
		fi
		[[ $(sb_flags "$lv") == "$DR_FLAGS_UGACL" ]] || warn "pool$n incompat_flags $(sb_flags "$lv") differ from UGOS's $DR_FLAGS_UGACL (a later mount added a feature)"
	done
else
	pass "both pools carry the UGACL bit: nothing on them to undo"
fi
# Every superblock copy (flags and UGREEN's tail) as 02 found it before the cutover; a mismatch is a
# FAIL and keeps the hold: UGOS gets to see these pools only as it left them.
for n in 2 1; do sb_as_recorded "$n"; done

# ---- 2. the system disk ------------------------------------------------------------------------
if ((restore)); then
	if mountpoint -q /mnt; then run umount -R /mnt || die "cannot unmount /mnt"; fi
	check_system_disk "$dev"
	# A reset while the image goes back leaves a half-written UGOS: stop in the setup instead.
	fw_ui_arm "the rollback's dd: a half-written system disk"
	rw_allow disk "$DR_SYSTEM_DISK" "rollback: the UGOS image back onto the system disk"
	size=$(blockdev --getsize64 "$dev")
	w=$DR_RUN/rollback-stream
	rm -rf "$w"
	mkdir -p "$w"
	mkfifo "$w/hash" "$w/count"
	sha256sum <"$w/hash" | cut -d' ' -f1 >"$w/hash.out" &
	p1=$!
	wc -c <"$w/count" | tr -d ' ' >"$w/count.out" &
	p2=$!
	info "writing the image to $dev ($size bytes) from stdin; nothing on the box boots until it is through"
	start=$SECONDS
	rc=0
	zstd -dc | tee "$w/hash" "$w/count" | dd of="$dev" bs=4M iflag=fullblock oflag=direct status=none || rc=$?
	wait "$p1" "$p2"
	info "written in $((SECONDS - start)) s"
	((rc == 0)) || die "the restore pipeline failed (exit $rc): the system disk is incomplete; stream it again"
	[[ $(cat "$w/count.out") == "$size" ]] && pass "the stream was exactly the disk's $size bytes" ||
		die "the stream was $(cat "$w/count.out") bytes, the disk $size: not this disk's image"
	[[ $(cat "$w/hash.out") == "$raw_sha" ]] && pass "the stream hashes like the image ($raw_sha)" ||
		die "the stream hashed $(cat "$w/hash.out"), expected $raw_sha: stream it again"
	blockdev --flushbufs "$dev"
	reread=$(dd if="$dev" bs=4M iflag=direct status=none | sha256sum | cut -d' ' -f1)
	[[ $reread == "$raw_sha" ]] && pass "the system disk reads back byte-identical to the image" ||
		die "the system disk reads back as $reread, not $raw_sha"
	blockdev --rereadpt "$dev" || true
	udevadm settle
	sgdisk -v "$dev" >"$DR_RUN/rollback-sgdisk.txt" 2>&1 || true
	grep -q 'No problems found' "$DR_RUN/rollback-sgdisk.txt" && pass "sgdisk -v: UGOS's GPT is consistent" ||
		fail "sgdisk -v reports problems (see $DR_RUN/rollback-sgdisk.txt)"
	rw_revoke "$DR_SYSTEM_DISK"
	# Done in this boot: a second run needs no image any more.
	rm -f "$DR_RUN/05-started"
	printf '%s raw %s\n' "$(date -Is)" "$raw_sha" >"$DR_RUN/rollback-system-disk"
	sys_changed=0
else
	sgdisk -v "$dev" >"$DR_RUN/rollback-sgdisk.txt" 2>&1 || true
	grep -q 'No problems found' "$DR_RUN/rollback-sgdisk.txt" && pass "the system disk is UGOS's: no disko partitions, its GPT is consistent" ||
		fail "the system disk's GPT has problems ($DR_RUN/rollback-sgdisk.txt): a restore cut short? Run again with --restore-system-disk"
fi

# ---- 3. EFI ------------------------------------------------------------------------------------
if [[ -d /sys/firmware/efi/efivars ]] && efibootmgr -v >"$DR_RUN/rollback-efibootmgr-before.txt" 2>&1; then
	# bootctl creates "Linux Boot Manager" and, with current systemd, "Fallback Linux Boot Manager".
	while read -r num; do
		run efibootmgr -q -b "$num" -B && pass "deleted EFI entry Boot$num (systemd-boot, from 05)" || fail "could not delete Boot$num"
	done < <(sed -nE 's/^Boot([0-9A-Fa-f]{4})\*? +(Fallback )?Linux Boot Manager.*/\1/p' "$DR_RUN/rollback-efibootmgr-before.txt")
	# The order 00 recorded, without systemd-boot's entries, by their description in that record
	# (a record from a fresh boot after 05 has them first).
	order=''
	if [[ -n $order_rec ]]; then
		for b in $(sed -n 's/^BootOrder: *//p' "$order_rec" | tr ',' ' '); do
			desc=$(sed -nE "s/^Boot${b}\\*? +//Ip" "$order_rec" | head -n 1)
			case $desc in
			"Linux Boot Manager"* | "Fallback Linux Boot Manager"*) info "Boot$b ($desc) is systemd-boot's: not part of the order to restore" ;;
			*) order+=${order:+,}$b ;;
			esac
		done
	fi
	now_order=$(efibootmgr | sed -n 's/^BootOrder: *//p')
	if [[ -n $order && $order == "$now_order" ]]; then
		pass "BootOrder is $order, as 00 found it"
	elif [[ -n $order ]]; then
		ok=1
		for b in ${order//,/ }; do grep -qi "^Boot$b" <(efibootmgr) || ok=0; done
		if ((ok)); then
			run efibootmgr -q -o "$order" && pass "BootOrder back to $order (as 00 found it)" || fail "could not set BootOrder $order"
		else
			fail "an entry of the recorded BootOrder $order is gone: set the order by hand (efibootmgr -o)"
		fi
	else
		warn "no recorded BootOrder (00's efibootmgr.txt): left as it is"
	fi
	for v in LoaderEntryPreferred LoaderEntryDefault LoaderEntryOneShot; do
		f=/sys/firmware/efi/efivars/$v-$LOADER_GUID
		if [[ -e $f ]]; then
			chattr -i "$f" 2>/dev/null || true
			rm -f "$f" && pass "cleared $v" || fail "could not clear $v"
		fi
	done
	efibootmgr -v >"$DR_RUN/rollback-efibootmgr-after.txt" 2>&1 || true
	sed 's/^/      /' "$DR_RUN/rollback-efibootmgr-after.txt" >&2
elif ((restore)); then
	fail "no EFI variables: if 05's boot entry is first in the firmware's order, the firmware skips it once its ESP is gone (check in the BIOS)"
fi

# ---- 4. down, read-only, unheld ------------------------------------------------------------------
for n in 1 2; do
	vg=DR_POOL${n}_VG
	run vgchange --config 'global { metadata_read_only = 1 }' --activate n "${!vg}" || fail "could not deactivate ${!vg}"
done
for n in 1 2; do [[ -e /sys/block/md$n ]] && { run mdadm --stop "$(md_dev "$n")" || fail "could not stop md$n"; }; done
for id in "${DR_MD1_MEMBERS[@]}" "${DR_MD2_MEMBERS[@]}"; do
	grep -q " $id " "$DR_RW_ALLOW" 2>/dev/null && rw_revoke "$id"
done
assert_no_writes
((${#DR_FAILS[@]} == 0)) && fw_ui_disarm "the rollback is through: the reboot is a normal one"
if ((${#DR_FAILS[@]} == 0)); then
	hold_clear pools-modified
	info "UGOS can come back: systemctl reboot, then ugos-post-check.sh on UGOS (RUNBOOK)."
	info "pool1's quotas stay disabled (UGOS's storage UI can enable them again; that takes a rescan)."
else
	info "something is off: read the log above before rebooting (the hold stays$(fw_ui_armed && echo ", and BOOT_TO_FW_UI stays armed"))."
fi
