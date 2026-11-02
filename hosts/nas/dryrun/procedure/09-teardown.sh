#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR disable=SC2015
# 09 teardown: stop docker and the pool1 check, unmount everything, remove the pool overlays
# and their RAM COW, re-hash the origin regions recorded by 03 and the PV areas recorded by
# 01, deactivate the LVs, stop md, remove the member overlays, compare every member's md
# metadata (raw bytes before the data area, --examine, --examine-bitmap) with what 01 read
# before assembling, and confirm no write ever reached a physical disk. Then: systemctl reboot.
# (pass/warn/fail always return 0, so `cond && pass || fail` is a safe if/else: SC2015 off.)
# shellcheck source=lib.sh
. "${BASH_SOURCE[0]%/*}/lib.sh"
dr_init 09-teardown
dr_guard

# Whatever stops this step early (a busy mount, say), the write counters still get printed.
counters_done=0
dr_finally() {
	((counters_done)) && return 0
	show_write_counters
	assert_no_writes
}

for u in dryrun-dockerd dryrun-docker-watch dryrun-check-pool1 dryrun-check-pool2 dryrun-inventory; do
	if systemctl is-active --quiet "$u"; then run systemctl stop "$u" || fail "could not stop $u"; fi
done
[[ -e /run/netns/dryrun-docker ]] && run ip netns delete dryrun-docker

# Unmount everything backed by the overlays, the LVs, md or a physical disk (deepest first).
mapfile -t mps < <(findmnt -rn -o TARGET,SOURCE | awk '$2 ~ "^/dev/(mapper/|md|dm-|sd|nvme)" {print $1}' | sort -r)
for mp in "${mps[@]}"; do run umount "$mp" || die "cannot unmount $mp (fuser -vm $mp)"; done
left=$(findmnt -rn -o SOURCE | grep -E '^/dev/(mapper/|md|dm-|sd|nvme)' || true)
[[ -z $left ]] && pass "nothing disk-backed is mounted" || die "still mounted: $left"

for n in 1 2; do
	if dm_exists "$(ov_name "$n")"; then assert_overlay "$n"; fi
	remove_snapshot "$(ov_name "$n")"
	dm_exists "$(ov_name "$n")" || pass "overlay $(ov_name "$n") removed"
done
remove_snapshot drm-usb # the backup disk's snapshot from step 05
# Step 08 removes its per-partition fsck snapshots itself, unless it was interrupted.
while read -r name _; do
	if [[ $name == drm-sys-* ]]; then remove_snapshot "$name"; fi
done < <(dmsetup ls 2>/dev/null || true)

# The origins must read exactly as before the overlays existed.
for n in 1 2; do
	rec=$DR_RUN/03-origin-pool$n.sha256
	origin=$(lv_dev "$n")
	if [[ ! -e $rec ]]; then
		info "no origin hashes recorded for pool$n (step 03 did not run)"
	elif [[ ! -b $origin ]]; then
		fail "cannot re-check pool$n: $origin is gone"
	else
		size=$(blockdev --getsize64 "$origin")
		m=$((1 << 20))
		while read -r what want; do
			case $what in
			head64m) off=0 len=$((64 * m)) ;;
			tail64m) off=$((size - 64 * m)) len=$((64 * m)) ;;
			sb@*) off=${what#sb@} len=4096 ;;
			*) continue ;;
			esac
			[[ $(hash_region "$origin" "$off" "$len") == "$want" ]] && pass "pool$n origin $what unchanged" ||
				fail "pool$n origin $what CHANGED"
		done <"$rec"
		[[ $(sb_flags "$origin") == "$DR_FLAGS_UGACL" ]] && pass "pool$n origin still has incompat_flags $DR_FLAGS_UGACL" ||
			fail "pool$n origin incompat_flags are $(sb_flags "$origin")"
	fi
done

for n in 1 2; do
	rec=$DR_RUN/01-md$n-hashes.txt dev=$(md_dev "$n")
	if [[ -e $rec && -b $dev ]]; then
		size=$(blockdev --getsize64 "$dev")
		now=$(printf 'head %s\ntail %s\n' "$(hash_region "$dev" 0 $((1 << 20)))" \
			"$(hash_region "$dev" $((size - (1 << 20))) $((1 << 20)))")
		[[ $now == "$(cat "$rec")" ]] && pass "md$n PV label/metadata area and tail unchanged" ||
			fail "md$n PV area CHANGED"
	fi
done

for n in 1 2; do
	vg=DR_POOL${n}_VG
	if [[ -e $(lv_dev "$n") ]]; then
		run vgchange --config 'global { metadata_read_only = 1 }' --activate n "${!vg}" || fail "could not deactivate ${!vg}"
	fi
	[[ -e $(lv_dev "$n") ]] && fail "$(lv_dev "$n") still active" || pass "VG ${!vg} deactivated"
done
for n in 1 2; do
	if [[ -e /sys/block/md$n ]]; then run mdadm --stop "$(md_dev "$n")" || fail "could not stop md$n"; fi
	[[ -e /sys/block/md$n ]] && fail "md$n still assembled" || pass "md$n stopped"
done
udevadm settle
# What md wrote into the member overlays (its bitmap superblock) dies with them.
for id in "${DR_MD1_MEMBERS[@]}" "${DR_MD2_MEMBERS[@]}"; do
	remove_snapshot "$(member_ov "$id")"
done
if mountpoint -q "$DR_COW_DIR"; then run umount "$DR_COW_DIR"; fi
left=$(dmsetup info -c --noheadings -o name 2>/dev/null | grep -v '^No devices found' || true)
[[ -z $left ]] && pass "no device-mapper devices left" || fail "device-mapper devices left: $left"

# Every member's md metadata must be byte-identical to what 01 read before assembling: the raw
# bytes up to the data offset (O_DIRECT, page cache dropped first), and what mdadm decodes.
for id in "${DR_MD1_MEMBERS[@]}" "${DR_MD2_MEMBERS[@]}"; do
	was=$DR_RUN/01-member-$id now=$DR_RUN/09-member-$id
	if [[ ! -s $was.head ]]; then
		info "no md metadata recorded for $id (step 01 did not get that far)"
		continue
	fi
	member_record "$id" "$now" || fail "cannot re-read the md metadata of $id"
	[[ $(cat "$now.head") == "$(cat "$was.head")" ]] &&
		pass "$id: bytes 0..$(cut -d' ' -f1 "$was.head") (superblock, bitmap) unchanged" ||
		fail "$id: raw md metadata area CHANGED ($was.head vs $now.head)"
	for opt in examine examine-bitmap; do
		f=${opt#examine-} # the record files are .examine and .bitmap
		if diff -u "$was.$f" "$now.$f" >"$now.$f.diff"; then
			pass "$id: mdadm --$opt output unchanged"
		else
			fail "$id: mdadm --$opt output CHANGED (see $now.$f.diff)"
		fi
	done
	info "$id: md events $(sed -n 's/^ *Events : //p' "$now.examine") (as before 01)"
done

assert_phys_ro
assert_no_writes
counters_done=1
# Everything below /run/dryrun lives in RAM and dies with the reboot.
info "Copy the logs off the box first, e.g. on surface:"
info "  ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@${DR_ADDRESS%/*} \\"
info "    'tar -C /run -czf - --exclude=dryrun/mnt --exclude=dryrun/cow --exclude=dryrun/docker dryrun' > nas-dryrun-logs-$(date +%F).tgz"
if ((${#DR_FAILS[@]} == 0)); then
	info "All clear. Then return to UGOS with:  systemctl reboot"
else
	info "Something is off: keep this session open, read the log above, then decide (systemctl reboot returns to UGOS)."
fi
