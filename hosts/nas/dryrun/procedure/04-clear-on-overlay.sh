#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR disable=SC2015
# 04 clear on overlay: `ugreen-btrfstune --ugacl 0` on pool2ov, then pool1ov (never on
# anything that is not one of our dm-snapshots), flags must then read 0x361. Then a stock
# `btrfs check --readonly` of pool2ov (mandatory).
#
# Usage: dryrun-04-clear-on-overlay [--check-pool1] [--recheck]
#   --check-pool1  also start `btrfs check --readonly --mode lowmem` of pool1ov in the
#                  background (unit dryrun-check-pool1, time-boxed by DR_POOL1_CHECK_TIMEBOX).
#                  pool1 has ~46 GiB of metadata and 167 subvolumes on HDD RAID5: expect it
#                  to take hours; it is informational. Step 05 waits until it is done.
#   --recheck      run the pool2 check again even if it already passed.
# (pass/warn/fail always return 0, so `cond && pass || fail` is a safe if/else: SC2015 off.)
# shellcheck source=lib.sh
. "${BASH_SOURCE[0]%/*}/lib.sh"
dr_init 04-clear-on-overlay
require_pass 03-overlay
dr_guard

check_pool1=0 recheck=0
for a in "$@"; do
	case $a in
	--check-pool1) check_pool1=1 ;;
	--recheck) recheck=1 ;;
	*) die "unknown argument $a" ;;
	esac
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
if [[ $recheck == 0 && -e $DR_RUN/04-check-pool2.rc ]]; then
	info "pool2 check already ran (rc=$(cat "$DR_RUN/04-check-pool2.rc")); --recheck to repeat"
else
	info "btrfs check --readonly $(ov_dev 2), output in $log2"
	start=$(date +%s)
	rc=0
	btrfs check --readonly "$(ov_dev 2)" >"$log2" 2>&1 || rc=$?
	echo "$rc" >"$DR_RUN/04-check-pool2.rc"
	info "btrfs check took $(($(date +%s) - start))s"
fi
rc=$(cat "$DR_RUN/04-check-pool2.rc")
sed 's/^/      | /' "$log2" >&2
# Errors outside the quota-group section are real; qgroup count differences alone are
# expected, UGOS left pool2's qgroups marked inconsistent.
real=$(awk '/checking quota groups/ { q = 1 } /^found [0-9]+ bytes used/ { q = 0 } !q' "$log2" |
	grep -Ei 'error|corrupt|mismatch|wanted|invalid|failed|missing|unknown' | grep -v 'no error found' || true)
if [[ $rc == 0 ]]; then
	pass "btrfs check --readonly of pool2 is clean"
elif [[ -z $real ]]; then
	warn "btrfs check of pool2 exited $rc, only quota-group accounting differs (pool2 qgroups are known inconsistent)"
else
	fail "btrfs check of pool2 exited $rc with errors outside the qgroup section (review $log2)"
fi

if [[ $check_pool1 == 1 ]]; then
	if systemctl is-active --quiet dryrun-check-pool1.service; then
		info "pool1 check already running (systemctl status dryrun-check-pool1)"
	else
		rm -f "$DR_RUN/04-check-pool1.rc"
		systemctl reset-failed dryrun-check-pool1.service 2>/dev/null || true
		run systemd-run --unit=dryrun-check-pool1 --description="dry run: lowmem btrfs check of pool1ov" \
			-p RuntimeMaxSec="$DR_POOL1_CHECK_TIMEBOX" -p Nice=10 \
			"$(command -v bash)" -c "$(command -v btrfs) check --readonly --mode lowmem $(ov_dev 1) >$DR_RUN/04-check-pool1.log 2>&1; echo \$? >$DR_RUN/04-check-pool1.rc"
		info "pool1 lowmem check started (time box $DR_POOL1_CHECK_TIMEBOX): tail -f $DR_RUN/04-check-pool1.log;" \
			"result lands in $DR_RUN/04-check-pool1.rc; dryrun-status shows it"
	fi
else
	info "pool1 btrfs check skipped (optional: --check-pool1, lowmem, background, time-boxed)"
fi
assert_no_writes
