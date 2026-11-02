#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR disable=SC2015
# 04 clear on overlay: `ugreen-btrfstune --ugacl 0` on pool2ov, then pool1ov (never on
# anything that is not one of our dm-snapshots), flags must then read 0x361. Then a stock
# `btrfs check --readonly` of pool2ov (mandatory). Both checks run as transient units capped
# by MemoryMax and RuntimeMaxSec: the COW files live in the same RAM.
#
# Usage: dryrun-04-clear-on-overlay [--check-pool1] [--recheck] [--memmax SIZE] [--timebox SPAN]
#   --check-pool1  also start `btrfs check --readonly --mode lowmem` of pool1ov in the
#                  background (unit dryrun-check-pool1, capped by DR_POOL1_CHECK_TIMEBOX and
#                  DR_POOL1_CHECK_MEMMAX). pool1 has ~46 GiB of metadata and 167 subvolumes on
#                  HDD RAID5: expect it to take hours; it is informational. 05 waits for it.
#   --recheck      run the pool2 check again even if it already ran.
#   --memmax, --timebox  pool2 check caps (default DR_POOL2_CHECK_MEMMAX/_TIMEBOX).
# (pass/warn/fail always return 0, so `cond && pass || fail` is a safe if/else: SC2015 off.)
# shellcheck source=lib.sh
. "${BASH_SOURCE[0]%/*}/lib.sh"
dr_init 04-clear-on-overlay
require_pass 03-overlay
dr_guard

check_pool1=0 recheck=0 memmax=$DR_POOL2_CHECK_MEMMAX timebox=$DR_POOL2_CHECK_TIMEBOX
while (($#)); do
	case $1 in
	--check-pool1) check_pool1=1 ;;
	--recheck) recheck=1 ;;
	--memmax | --timebox)
		[[ -n ${2:-} ]] || die "$1 needs a value"
		if [[ $1 == --memmax ]]; then memmax=$2; else timebox=$2; fi
		shift
		;;
	*) die "unknown argument $1" ;;
	esac
	shift
done

for n in 2 1; do
	ov=$(ov_dev "$n")
	assert_overlay "$n"
	findmnt -S "$ov" >/dev/null && die "$ov is mounted; btrfstune needs it unmounted"
	flags=$(sb_flags "$ov")
	if [[ $flags == "$DR_FLAGS_STOCK" ]]; then
		pass "pool$n overlay already reads $flags (cleared earlier)"
	elif [[ $flags == "$DR_FLAGS_UGACL" ]]; then
		before=$(dmsetup status "$(ov_name "$n")")
		run ugreen-btrfstune --ugacl 0 "$ov" || fail "ugreen-btrfstune --ugacl 0 on $ov exited non-zero"
		flags=$(sb_flags "$ov")
		[[ $flags == "$DR_FLAGS_STOCK" ]] && pass "pool$n overlay incompat_flags now $flags" ||
			fail "pool$n overlay incompat_flags $flags after btrfstune, expected $DR_FLAGS_STOCK"
		info "pool$n COW before: $before"
		info "pool$n COW after:  $(dmsetup status "$(ov_name "$n")")"
	else
		fail "pool$n overlay has unexpected incompat_flags $flags"
	fi
	origin_flags=$(sb_flags "$(lv_dev "$n")")
	[[ $origin_flags == "$DR_FLAGS_UGACL" ]] && pass "pool$n origin still reads $origin_flags (untouched)" ||
		fail "pool$n ORIGIN reads $origin_flags"
	btrfs inspect-internal dump-super "$ov" >"$DR_RUN/04-superblock-pool${n}ov.txt"
done

# Stock btrfs check of pool2 (≈6 GiB metadata on NVMe: minutes, a few GiB of RAM).
log2=$DR_RUN/04-check-pool2.log
if [[ $recheck == 0 && -s $DR_RUN/04-check-pool2.rc ]]; then
	info "pool2 check already ran (rc=$(cat "$DR_RUN/04-check-pool2.rc")); --recheck to repeat"
else
	info "btrfs check --readonly $(ov_dev 2) in unit dryrun-check-pool2" \
		"(MemoryMax=$memmax, RuntimeMaxSec=$timebox), output in $log2"
	start=$(date +%s)
	check_unit 2 wait "$timebox" "$memmax" 0
	info "btrfs check took $(($(date +%s) - start))s"
fi
rc=$(cat "$DR_RUN/04-check-pool2.rc")
if [[ -e $log2 ]]; then sed 's/^/      | /' "$log2" >&2; fi
# Errors outside the quota-group section are real; qgroup count differences alone are
# expected, UGOS left pool2's qgroups marked inconsistent.
real=$({ awk '/checking quota groups/ { q = 1 } /^found [0-9]+ bytes used/ { q = 0 } !q' "$log2" 2>/dev/null || true; } |
	grep -Ei 'error|corrupt|mismatch|wanted|invalid|failed|missing|unknown' | grep -v 'no error found' || true)
if [[ $rc == 0 ]]; then
	pass "btrfs check --readonly of pool2 is clean"
elif [[ $rc == killed* || $rc == 137 ]]; then
	fail "btrfs check of pool2 was stopped by its cap: $rc (MemoryMax=$memmax, RuntimeMaxSec=$timebox);" \
		"rerun with --recheck --memmax SIZE / --timebox SPAN"
elif [[ -z $real ]]; then
	warn "btrfs check of pool2 exited $rc, only quota-group accounting differs (pool2 qgroups are known inconsistent)"
else
	fail "btrfs check of pool2 exited $rc with errors outside the qgroup section (review $log2)"
fi

if [[ $check_pool1 == 1 ]]; then
	if systemctl is-active --quiet dryrun-check-pool1.service; then
		info "pool1 check already running (systemctl status dryrun-check-pool1)"
	else
		check_unit 1 background "$DR_POOL1_CHECK_TIMEBOX" "$DR_POOL1_CHECK_MEMMAX" 10 --mode lowmem
		info "pool1 lowmem check started (RuntimeMaxSec=$DR_POOL1_CHECK_TIMEBOX, MemoryMax=$DR_POOL1_CHECK_MEMMAX):" \
			"tail -f $DR_RUN/04-check-pool1.log; result lands in $DR_RUN/04-check-pool1.rc; dryrun-status shows it"
	fi
else
	info "pool1 btrfs check skipped (optional: --check-pool1, lowmem, background, time-boxed)"
fi
assert_no_writes
