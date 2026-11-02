#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR disable=SC2015
# 02 expect mount failure: both LVs must carry UGREEN's UGACL incompat bit, and a stock
# kernel must refuse to mount pool2 because of it. That refusal confirms the diagnosis the
# whole migration plan rests on (vault plan, "The blocker").
# (pass/warn/fail always return 0, so `cond && pass || fail` is a safe if/else: SC2015 off.)
# shellcheck source=lib.sh
. "${BASH_SOURCE[0]%/*}/lib.sh"
dr_init 02-expect-mount-failure
require_pass 01-assemble-ro
dr_guard

for n in 1 2; do
	dev=$(lv_dev "$n")
	label=DR_POOL${n}_LABEL fsuuid=DR_POOL${n}_FSUUID
	run btrfs inspect-internal dump-super "$dev" >/dev/null || die "cannot read the superblock of $dev"
	btrfs inspect-internal dump-super "$dev" >"$DR_RUN/02-superblock-pool$n.txt"
	flags=$(sb_flags "$dev")
	[[ $flags == "$DR_FLAGS_UGACL" ]] && pass "pool$n incompat_flags $flags (UGACL bit set, as on UGOS)" ||
		fail "pool$n incompat_flags $flags, expected $DR_FLAGS_UGACL"
	[[ $(sb_field "$dev" label) == "${!label}" ]] && pass "pool$n label ${!label}" ||
		fail "pool$n label is $(sb_field "$dev" label)"
	[[ $(sb_field "$dev" fsid) == "${!fsuuid}" ]] && pass "pool$n fsid ${!fsuuid}" ||
		fail "pool$n fsid is $(sb_field "$dev" fsid)"
done

dev=$(lv_dev 2)
mp=$DR_MNT/expect-fail
mkdir -p "$mp"
if mountpoint -q "$mp"; then umount "$mp"; fi
mark=$(klog_mark 02)
if out=$(mount -t btrfs -o ro,rescue=nologreplay "$dev" "$mp" 2>&1); then
	umount "$mp"
	fail "a stock kernel MOUNTED pool2 with the UGACL bit set: the diagnosis is wrong, stop and rethink"
else
	info "mount refused: $out"
	sleep 1
	klog_since "$mark" >"$DR_RUN/02-mount-refusal.txt"
	sed 's/^/      | /' "$DR_RUN/02-mount-refusal.txt" >&2
	if grep -Eq '(unknown incompat|unsupported optional) features \(0x4000000000000000\)' "$DR_RUN/02-mount-refusal.txt"; then
		pass "kernel refused pool2 exactly because of the UGACL bit (0x4000000000000000)"
	else
		fail "mount failed, but not with the expected unsupported-feature message"
	fi
fi
assert_no_writes
