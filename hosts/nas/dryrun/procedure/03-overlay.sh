#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR disable=SC2015
# 03 overlay: a dm-snapshot over each read-only LV, with a sparse COW file in RAM, as
# /dev/mapper/pool1ov and pool2ov. Every later write (btrfstune's transaction, the rw
# mounts) lands in RAM; the LVs fill their VGs, so a raw dm snapshot is the only option.
# Also records hashes of fixed regions of each origin for the "nothing changed" proof in 09.
# (pass/warn/fail always return 0, so `cond && pass || fail` is a safe if/else: SC2015 off.)
# shellcheck source=lib.sh
. "${BASH_SOURCE[0]%/*}/lib.sh"
dr_init 03-overlay
require_pass 02-expect-mount-failure
dr_guard

cow_tmpfs
pass "COW tmpfs: $(df -h --output=size,avail "$DR_COW_DIR" | tail -1 | xargs)"

# Byte ranges hashed on each origin: first and last 64 MiB plus every btrfs superblock copy.
regions() { # <size>
	local size=$1 m=$((1 << 20)) off
	printf 'head64m 0 %s\n' $((64 * m))
	for off in $((64 << 10)) $((64 * m)) $((256 << 30)); do
		if ((off + 4096 <= size)); then printf 'sb@%s %s 4096\n' "$off" "$off"; fi
	done
	printf 'tail64m %s %s\n' $((size - 64 * m)) $((64 * m))
}

for n in 2 1; do
	name=$(ov_name "$n")
	origin=$(lv_dev "$n")
	cowsize=DR_COW_POOL$n
	[[ $(blockdev --getro "$origin") == 1 ]] || die "origin $origin is writable"
	if dm_exists "$name"; then info "$name already exists; verifying it"; fi
	make_snapshot "$name" "$origin" "${!cowsize}"
	assert_overlay "$n"
	[[ $(blockdev --getro "$(ov_dev "$n")") == 0 ]] && pass "$name is a writable snapshot of read-only $origin" ||
		die "$name is not writable"
	[[ $(blockdev --getsz "$(ov_dev "$n")") == "$(blockdev --getsz "$origin")" ]] && pass "$name has the size of its origin" ||
		fail "$name size differs from $origin"
	info "$name: $(dmsetup status "$name")"

	rec=$DR_RUN/03-origin-pool$n.sha256
	size=$(blockdev --getsize64 "$origin")
	if [[ -e $rec ]]; then
		info "origin hashes already recorded in $rec"
	else
		while read -r what off len; do
			printf '%s %s\n' "$what" "$(hash_region "$origin" "$off" "$len")"
		done < <(regions "$size") >"$rec.tmp"
		mv "$rec.tmp" "$rec"
		pass "recorded origin hashes of pool$n: $(cut -d' ' -f1 "$rec" | tr '\n' ' ')"
	fi
done
assert_no_writes
