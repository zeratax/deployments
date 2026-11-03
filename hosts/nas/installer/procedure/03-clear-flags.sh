#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR disable=SC2015
# 03 clear the UGACL bit on the real pools, pool2 first (smaller blast radius), then pool1, as
# the dry run rehearsed it on overlays: `ugreen-btrfstune --ugacl 0` (a transaction: <1 s on
# pool2, ~2 min on pool1). Before it, every superblock copy must read $DR_FLAGS_UGACL with
# UGREEN's tail $DR_UGACL_TAIL, as measured on the real box; after it, every copy the old flags
# without bit 62 (0x361) and a zeroed tail. Each pool is mounted read-only right after its clear
# and checked (kernel log, subvolumes) before the next one is touched. Then ~30 unchanged files
# are compared byte for byte with the latest restic snapshot on the USB disk (mounted through a
# RAM snapshot): without the disk, the key or enough unchanged files that is a FAIL
# (--restic-optional: a warning). Then the pools are remounted read-write as the NAS mounts them
# (/volume1, /home = @home, /volume2), 02's records go to pool2, and quotas are disabled (pool1's
# are on and inconsistent; `btrfs quota disable` took 49 ms in the dry run). Never a rescan.
#
# From the first btrfstune on, the image is HELD: the dead-man and the thermal guard no longer
# reboot, because a reboot would boot UGOS on pools without the UGACL bit (so a writable it87
# pwm channel is required first: held, the guard cools by driving the fans). And BOOT_TO_FW_UI is
# armed: an unplanned reset (panic, watchdog, mains) stops in the firmware setup instead of
# booting UGOS, until 05's rescue entry is in place. The way back is installer-rollback-to-ugos
# (`--ugacl 1` on both), tested in the VM.
#
# Usage: installer-03-clear-flags [--yes] [--keep-quota] [--restic-optional]
# (pass/warn/fail always return 0, so `cond && pass || fail` is a safe if/else: SC2015 off.)
# shellcheck source=lib-installer.sh
. "${BASH_SOURCE[0]%/*}/lib-installer.sh"
dr_init 03-clear-flags
keep_quota=0
DR_RESTIC_STRICT=1
while (($#)); do
	case $1 in
	--yes) DR_YES=1 ;;
	--keep-quota) keep_quota=1 ;;
	--restic-optional) DR_RESTIC_STRICT=0 ;;
	*) die "unknown argument $1" ;;
	esac
	shift
done
require_pass 02-assemble
dr_guard

for n in 1 2; do
	[[ -b $(lv_dev "$n") && $(blockdev --getro "$(lv_dev "$n")") == 0 ]] || die "$(lv_dev "$n") is not there read-write (02)"
done

clear_pool() { # <n> <mountpoint>
	local n=$1 mp=$2 dev before after kmark
	dev=$(lv_dev "$n")
	mountpoint -q "$mp" && [[ $(findmnt -n -o UUID "$mp") == "$(sb_field "$dev" fsid)" ]] && {
		pass "pool$n already mounted at $mp"
		return 0
	}
	if has_ugacl "$dev"; then
		before=$(flags_of "$dev")
		hold_set pools-modified "step 03 cleared the UGACL bit; a reboot would boot UGOS on the cleared pools: installer-rollback-to-ugos is the way back"
		fw_ui_armed || fw_ui_arm "03 to 05: UGOS would boot on cleared pools"
		info "pool$n: ugreen-btrfstune --ugacl 0 $dev (pool1 takes ~2 min: one transaction)"
		local start=$SECONDS
		run ugreen-btrfstune --ugacl 0 "$dev" || die "ugreen-btrfstune --ugacl 0 on pool$n failed"
		info "pool$n: btrfstune took $((SECONDS - start)) s"
		after=$(flags_of "$dev")
		((after == (before & ~UGACL_BIT))) && pass "pool$n incompat_flags $(hexflags "$after") (bit 62 cleared, nothing else changed)" ||
			die "pool$n incompat_flags $(hexflags "$after") after btrfstune, expected $(hexflags "$((before & ~UGACL_BIT))")"
		# Every copy, not just the primary: flags without bit 62, the tail as btrfstune leaves it.
		sb_copies_are "$n" "$(hexflags "$after")" "$DR_STOCK_TAIL" "after --ugacl 0" ||
			die "pool$n: a superblock copy is not what --ugacl 0 leaves (above): stop (rollback: installer-rollback-to-ugos)"
	else
		pass "pool$n incompat_flags $(sb_flags "$dev"): the UGACL bit is cleared already"
	fi
	[[ $(sb_flags "$dev") == "$DR_FLAGS_STOCK" ]] || warn "pool$n incompat_flags $(sb_flags "$dev") differ from the dry run's $DR_FLAGS_STOCK"
	# Readable now (btrfs-progs refuses the unknown bit). A read-write mount would resume a rescan
	# the fs was in the middle of: hours of metadata reads on pool1.
	[[ $(qgroup_flags "$dev") == *RESCAN* ]] && die "pool$n has a qgroup rescan pending; a rw mount would resume it"
	btrfs inspect-internal dump-super "$dev" >"$DR_RUN/03-superblock-pool$n.txt"
	kmark=$(klog_mark "03-pool$n")
	local start=$SECONDS
	mount_pool "$n" "$mp" ro subvolid=5
	info "pool$n: mounting took $((SECONDS - start)) s"
	sleep 1
	classify_klog "$kmark" "$DR_RUN/03-klog-pool$n.txt"
	local -n names=DR_POOL${n}_SUBVOL_NAMES
	for s in "${names[@]}"; do
		btrfs subvolume show "$mp/$s" >/dev/null 2>&1 && pass "pool$n subvolume $s present" || fail "pool$n subvolume $s missing"
	done
	unset -n names
	btrfs subvolume list -a "$mp" >"$DR_RUN/03-subvolumes-pool$n.txt"
	info "pool$n: $(wc -l <"$DR_RUN/03-subvolumes-pool$n.txt") subvolumes"
}

if has_ugacl "$(lv_dev 1)" || has_ugacl "$(lv_dev 2)"; then
	# Held from the first btrfstune on, the thermal guard cools by driving the fans: it must be able to.
	pwm=$(fan_control) && pass "fan control for the hold: $pwm" ||
		die "no writable it87 pwmN/pwmN_enable pair: the held image could not raise the fans (00 loads it87 on a pristine image)"
	# UGOS's superblocks, every copy, exactly as measured on the real box (README): anything else
	# and `--ugacl 1` would not give back what was there.
	for n in 2 1; do
		if has_ugacl "$(lv_dev "$n")"; then
			sb_copies_are "$n" "$DR_FLAGS_UGACL" "$DR_UGACL_TAIL" "as UGOS left it" ||
				die "pool$n: a superblock copy is not as UGOS leaves it (above): not clearing anything"
		fi
	done
	confirm clear "clear the UGACL bit on the real pools (installer-rollback-to-ugos sets it again)"
fi
clear_pool 2 /volume2
((${#DR_FAILS[@]} == 0)) || die "pool2 does not look right: stopping before pool1 is touched (rollback: installer-rollback-to-ugos)"
clear_pool 1 /volume1

# ---- restic: unchanged files, byte for byte, both pools mounted read-only ---------------------
if [[ $(findmnt -n -o OPTIONS /volume1) == ro,* && $(findmnt -n -o OPTIONS /volume2) == ro,* ]]; then
	restic_compare /volume1 /volume2
else
	info "pools already read-write (re-run): the restic comparison ran before"
fi
((${#DR_FAILS[@]} == 0)) || die "the pools differ from the backup, the comparison could not run (--restic-optional), or the kernel complained: stop here and decide (rollback: installer-rollback-to-ugos)"

# ---- read-write, as the NAS mounts them --------------------------------------------------------
kmark=$(klog_mark 03-rw)
mount_pool 2 /volume2 rw subvolid=5
mount_pool 1 /volume1 rw subvolid=5
mount_pool 1 /home rw subvol=@home
sleep 1
classify_klog "$kmark" "$DR_RUN/03-klog-rw.txt"
state_init
mark 03-flags-cleared "pool1 $(sb_flags "$(lv_dev 1)"), pool2 $(sb_flags "$(lv_dev 2)")"
# The first boot order 00 saw stays the one the rollback restores; 01's hash may be replaced
# only while 05 has not started (with a new image of the still untouched UGOS disk).
[[ -e $DR_RUN/00-efibootmgr.txt && ! -e $DR_STATE_DIR/00-efibootmgr.txt ]] && cp "$DR_RUN/00-efibootmgr.txt" "$DR_STATE_DIR/"
if [[ -e $DR_RUN/01-system-disk.sha256 ]]; then
	if marked 05-started; then
		cmp -s "$DR_RUN/01-system-disk.sha256" "$DR_STATE_DIR/01-system-disk.sha256" ||
			warn "05 has started: the state keeps 01's first hash, not this boot's"
	else
		cp -f "$DR_RUN/01-system-disk.sha256" "$DR_STATE_DIR/"
	fi
fi
# 02's records of the untouched disks (md metadata, GPT backups, superblock copies): the first
# ones stay, a later boot's 02 saw pools that were cleared already.
if [[ -d $DR_STATE_DIR/02 ]]; then
	info "02's first records are on pool2 already ($DR_STATE_DIR/02): kept"
else
	rm -rf "${DR_STATE_DIR:?}/02.tmp"
	install -d -m 0700 "$DR_STATE_DIR/02.tmp"
	cp -a "$DR_RUN"/02-member-* "$DR_RUN"/02-gpt-* "$DR_RUN/02-superblock-copies.txt" "$DR_RUN/02-assemble.log" "$DR_STATE_DIR/02.tmp/"
	sync -f "$DR_STATE_DIR/02.tmp"
	mv -T "$DR_STATE_DIR/02.tmp" "$DR_STATE_DIR/02"
	pass "02's records (md metadata, GPT backups, superblock copies) kept on pool2: $DR_STATE_DIR/02"
fi
sync -f "$DR_STATE_DIR"

# ---- quotas off (never a rescan) ---------------------------------------------------------------
for n in 2 1; do
	mp=/volume$n
	flags=$(qgroup_flags "$(lv_dev "$n")")
	if [[ -z $flags ]]; then
		pass "pool$n: quotas are off"
		continue
	fi
	if ((keep_quota)); then
		warn "pool$n: quotas ($flags) left on (--keep-quota)"
		continue
	fi
	btrfs qgroup show "$mp" >"$DR_RUN/03-qgroups-pool$n.txt" 2>&1 || true
	start=$(date +%s%N)
	run btrfs quota disable "$mp" || die "btrfs quota disable $mp failed"
	btrfs filesystem sync "$mp"
	info "pool$n: quota disable took $((($(date +%s%N) - start) / 1000000)) ms (was $flags)"
	[[ -z $(qgroup_flags "$(lv_dev "$n")") ]] && pass "pool$n: quotas off" || fail "pool$n still has qgroup flags $(qgroup_flags "$(lv_dev "$n")")"
done
mark 03-done
persist_logs
assert_no_writes
