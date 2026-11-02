#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR disable=SC2015
# 05 mount and verify: mount both overlays read-only on the stock kernel, classify the kernel
# log, count subvolumes, look at the share roots and their (now inert) UGACL xattrs, compare
# ~30 unchanged files against the restic repo on the USB disk, then mount pool1's overlay
# read-write (COW only) and test the planned share-root fix as jonaa vs ingo.
#
# Usage: dryrun-05-mount-verify [--skip-restic]
# (pass/warn/fail always return 0, so `cond && pass || fail` is a safe if/else: SC2015 off.)
# shellcheck source=lib.sh
. "${BASH_SOURCE[0]%/*}/lib.sh"
dr_init 05-mount-verify
require_pass 04-clear-on-overlay
dr_guard

skip_restic=0
for a in "$@"; do
	case $a in
	--skip-restic) skip_restic=1 ;;
	*) die "unknown argument $a" ;;
	esac
done

assert_no_background

mark=$(klog_mark 05-ro)
mount_ov 2 "$RO_OPTS"
mount_ov 1 "$RO_OPTS"
sleep 1
classify_klog "$mark" "$DR_RUN/05-klog-ro-mount.txt"
for n in 1 2; do
	info "pool$n qgroup status flags: $(qgroup_flags "$(ov_dev "$n")" || true) (empty = quotas off)"
done
# The share roots as the stock kernel sees them, before the rw test below changes them.
: >"$DR_RUN/05-share-roots.txt"

for n in 1 2; do
	mp=$(mnt_dir "$n")
	want=DR_POOL${n}_SUBVOLS
	local_names=DR_POOL${n}_SUBVOL_NAMES
	btrfs subvolume list -a "$mp" >"$DR_RUN/05-subvolumes-pool$n.txt"
	count=$(wc -l <"$DR_RUN/05-subvolumes-pool$n.txt")
	[[ $count == "${!want}" ]] && pass "pool$n has $count subvolumes, as surveyed" ||
		warn "pool$n has $count subvolumes, surveyed ${!want} (snapshot rotation since 2026-11-01?)"
	declare -n names=$local_names
	for s in "${names[@]}"; do
		btrfs subvolume show "$mp/$s" >/dev/null 2>&1 && pass "pool$n subvolume $s present" ||
			fail "pool$n subvolume $s missing"
	done
	unset -n names
	run btrfs filesystem df "$mp" || true
	btrfs qgroup show "$mp" >"$DR_RUN/05-qgroups-pool$n.txt" 2>&1 || true

	declare -n shares=DR_POOL${n}_SHARES
	for s in "${shares[@]}"; do
		root=$mp/$s
		if [[ ! -d $root ]]; then
			fail "share root $s missing on pool$n"
			continue
		fi
		perm=$(stat -c '%A %U:%G' "$root")
		stat -c '%a %A %u:%g %n' "$root" >>"$DR_RUN/05-share-roots.txt"
		[[ ${perm%% *} == "$DR_SHARE_PREDICTED" ]] && pass "share root $s is '$perm', as predicted" ||
			warn "share root $s is '$perm', predicted $DR_SHARE_PREDICTED root:root (record for samba.nix)"
		{
			echo "== $root ($perm)"
			getfattr --absolute-names -m - "$root" 2>&1 || true
			getfattr --absolute-names -d -m - "$root" 2>&1 || true
			getfacl --absolute-names "$root" 2>&1 || true
		} >>"$DR_RUN/05-share-xattrs.txt"
		nx=$(getfattr --absolute-names -m - "$root" 2>/dev/null | grep -cv '^#\|^$' || true)
		info "share root $s carries $nx xattr name(s); values in $DR_RUN/05-share-xattrs.txt"
	done
	unset -n shares
done

# ---- restic: ~30 files whose size and mtime still match the latest snapshot (lib.sh) -----
# The backup disk stays mounted (through its snapshot) until 09.
if [[ $skip_restic == 1 ]]; then
	info "restic comparison skipped (--skip-restic)"
else
	restic_compare "$(mnt_dir 1)" "$(mnt_dir 2)" keep
fi

# ---- the share-root fix, on pool1's COW (read-write mount of the overlay only) ----------
IFS=: read -r juid jgid jgroups <<<"$DR_JONAA"
IFS=: read -r iuid igid igroups <<<"$DR_INGO"
as() { # <uid> <gid> <groups> cmd...
	local u=$1 g=$2 gs=$3
	shift 3
	setpriv --reuid="$u" --regid="$g" --groups="$gs" --inh-caps=-all --bounding-set=-all -- "$@"
}
share_root_fix() {
	local s root mark
	mark=$(klog_mark 05-rw)
	mount_ov 1 "$RW_OPTS"
	sleep 1
	classify_klog "$mark" "$DR_RUN/05-klog-rw-mount.txt"
	for s in "${DR_POOL1_SHARES[@]}"; do
		root=$(mnt_dir 1)/$s
		[[ -d $root ]] || continue
		run chown "$DR_SHARE_OWNER" "$root"
		run chmod "$DR_SHARE_MODE" "$root"
		as "$juid" "$jgid" "$jgroups" ls "$root" >/dev/null 2>&1 && pass "jonaa can list $s after the fix" ||
			fail "jonaa cannot list $s after chown $DR_SHARE_OWNER/chmod $DR_SHARE_MODE"
		# shellcheck disable=SC2016 # $1 is expanded by the inner sh
		as "$juid" "$jgid" "$jgroups" sh -c 'f=$1/.dryrun-write-test && : >"$f" && rm "$f"' sh "$root" &&
			pass "jonaa can create files in $s (on the COW)" || fail "jonaa cannot write to $s"
		if as "$iuid" "$igid" "$igroups" ls "$root" >/dev/null 2>&1; then
			fail "ingo (not in admin) can list $s"
		else
			pass "ingo (uid $iuid, not in admin) is denied on $s"
		fi
	done
	info "COW use: pool1 $(dmsetup status "$(ov_name 1)" | awk '{print $4}'), pool2 $(dmsetup status "$(ov_name 2)" | awk '{print $4}') sectors"
	# Back to read-only; the share-root changes stay in pool1's COW for step 07.
	mount_ov 1 "$RO_OPTS"
}
if rescan_pending 1; then
	warn "pool1 has a qgroup rescan pending: skipped the rw share-root test (a rw mount would resume the rescan)"
else
	share_root_fix
fi
assert_no_writes
