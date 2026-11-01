#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR disable=SC2015
# 05b qgroups: quotas are enabled and inconsistent on both pools under UGOS, and the cutover
# will switch them off. Rehearse that on the read-write COW overlays: pool2, then pool1 if its
# COW has headroom. Record `btrfs qgroup show`, time `btrfs quota disable`, record what the
# kernel logs and how much COW it took. Never a rescan: a pool whose qgroup status has RESCAN
# set is skipped, because a rw mount alone would resume that rescan.
# (pass/warn/fail always return 0, so `cond && pass || fail` is a safe if/else: SC2015 off.)
# shellcheck source=lib.sh
. "${BASH_SOURCE[0]%/*}/lib.sh"
dr_init 05b-qgroups
require_pass 05-mount-verify
dr_guard
assert_no_background

cow_used() { dmsetup status "$(ov_name "$1")" | awk '{print $4}'; }
cow_pct() { cow_used "$1" | awk -F/ '{ printf "%d", $1 * 100 / $2 }'; }

for n in 2 1; do
	mp=$(mnt_dir "$n")
	flags=$(qgroup_flags "$(ov_dev "$n")")
	info "pool$n qgroup status flags: ${flags:-none}"
	if [[ -z $flags ]]; then
		info "pool$n: quotas are off, nothing to disable"
		continue
	fi
	if [[ $flags == *RESCAN* ]]; then
		warn "pool$n: a qgroup rescan is pending; skipped, since a rw mount would resume it"
		continue
	fi
	if ((n == 1 && $(cow_pct 1) >= DR_QGROUP_COW_MAX_PCT)); then
		warn "pool1: COW already $(cow_pct 1)% used, skipped the quota experiment"
		continue
	fi
	mountpoint -q "$mp" || mount_ov "$n" "$RO_OPTS"
	btrfs qgroup show "$mp" >"$DR_RUN/05b-qgroups-pool$n-before.txt" 2>&1 || true
	info "pool$n: $(grep -c '^0/' "$DR_RUN/05b-qgroups-pool$n-before.txt" || true) level-0 qgroups," \
		"listing in $DR_RUN/05b-qgroups-pool$n-before.txt"

	mark=$(klog_mark "05b-pool$n")
	mount_ov "$n" "$RW_OPTS"
	before=$(cow_used "$n")
	start=$(date +%s%N)
	rc=0
	run btrfs quota disable "$mp" || rc=$?
	ms=$((($(date +%s%N) - start) / 1000000))
	sync
	sleep 1
	after=$(cow_used "$n")
	classify_klog "$mark" "$DR_RUN/05b-klog-pool$n.txt"
	info "pool$n kernel log during the rw mount and quota disable:"
	sed 's/^/      | /' "$DR_RUN/05b-klog-pool$n.txt" >&2
	((rc == 0)) && pass "pool$n: btrfs quota disable took ${ms} ms; COW sectors used ${before} -> ${after}" ||
		fail "pool$n: btrfs quota disable failed (exit $rc)"
	btrfs qgroup show "$mp" >"$DR_RUN/05b-qgroups-pool$n-after.txt" 2>&1 || true
	mount_ov "$n" "$RO_OPTS"
	[[ -z $(qgroup_flags "$(ov_dev "$n")") ]] && pass "pool$n overlay has no quota tree any more" ||
		fail "pool$n overlay still has qgroup status flags $(qgroup_flags "$(ov_dev "$n")")"
done
assert_no_writes
