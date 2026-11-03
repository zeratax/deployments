#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR disable=SC2015
# 04 prepare the pools for the first NixOS boot, with the NAS config's own logic and lists:
#  1. record the owner and mode of every path the NAS's tmpfiles rules set (storage.nix
#     50-nas-roots: share roots, Media libraries, homes): the rollback puts them back;
#  2. move aside what would bite at the first boot: ~/.config/systemd/user (it would shadow the
#     NixOS user units) and ~/.local/share/systemd/timers (Persistent= timers would catch up at
#     once; without stamps they just wait for their next elapse). Renamed, not deleted, and
#     recorded before the rename;
#  3. a tar of docker's metadata (image, network, containers, volumes/metadata.db; docker is not
#     running here, so it is consistent), on pool1: the rollback restores it once NixOS's
#     docker 29 has touched the data-root (CUTOVER-NOTES-services.md);
#  4. those tmpfiles rules, as nas-roots-* would apply them; and on Paperless/consume the POSIX ACL
#     g:admin:rwx (access and default), its getfacl record first: Paperless runs as root
#     (USERMAP_UID=0) and chowns consume to 0:0 at every start, so SMB (forced to jonaa:admin)
#     writes there through the ACL, which survives the chown;
#  5. the target's nas-normalize-ownership script with its list (cutover.nix, OWNERSHIP.md):
#     root:root -> owner, each tree's before-list durable in $DR_RECORDS_DIR first;
#  6. `chmod u+rwX` below DR_MODE_TREES only (~/projects: mode-000 node_modules and of-dl dirs,
#     two 0200 dirs), each tree's before-modes recorded the same way (modes-before-*);
#  7. checks: no root:root left in the listed trees, every share's nas-smb-guard accepts, every
#     rule's path has the rule's owner and mode, jonaa can enter them and walk ~/projects, ingo
#     cannot enter the admin shares.
# Re-runnable: a part that has its record already applies the record again (chown --from=0:0 and
# chmod u+rwX are idempotent), which finishes a run that was cut short; the record stays the
# first one.
# Usage: installer-04-prepare-pools [--skip-normalize]
# (pass/warn/fail always return 0, so `cond && pass || fail` is a safe if/else: SC2015 off.)
# shellcheck source=lib-installer.sh
. "${BASH_SOURCE[0]%/*}/lib-installer.sh"
dr_init 04-prepare-pools
skip_normalize=0
while (($#)); do
	case $1 in
	--skip-normalize) skip_normalize=1 ;;
	*) die "unknown argument $1" ;;
	esac
	shift
done
require_pass 03-clear-flags
dr_guard
assert_pools_rw
state_init
home=$DR_JONAA_HOME

# The paths the NAS's rules set, with the owner and mode they set (z: only if the path exists).
roots=()
declare -A want=()
while read -r type path mode user group _; do
	[[ $type == z ]] || continue
	roots+=("$path")
	want[$path]="${mode#0} $user:$group"
done <"$DR_ROOTS_RULES"
((${#roots[@]} > 0)) || die "no z rules in $DR_ROOTS_RULES"

# ---- 1. owners and modes before -----------------------------------------------------------------
before=$DR_STATE_DIR/04-roots-before.txt
if [[ -e $before ]]; then
	info "roots recorded already ($before)"
else
	for p in "${roots[@]}"; do
		[[ -e $p ]] && stat -c '%a %u %g %n' "$p"
	done >"$before.tmp"
	sync "$before.tmp"
	mv "$before.tmp" "$before"
	sync -f "$DR_STATE_DIR"
	pass "owner/mode of $(wc -l <"$before") roots recorded in $before"
fi

# ---- 2. out of the way, renamed ------------------------------------------------------------------
moved=$DR_STATE_DIR/04-moved.txt
move_aside() { # <path> <new name>
	local from=$1 to=$2
	if [[ -e $to ]]; then
		info "$to exists already (moved earlier)"
	elif [[ -e $from ]]; then
		# The record first: a rename that happened is always in it.
		grep -qxF "$from"$'\t'"$to" "$moved" 2>/dev/null || printf '%s\t%s\n' "$from" "$to" >>"$moved"
		sync "$moved"
		run mv -T -- "$from" "$to" || die "cannot move $from aside"
		sync -f "$(dirname "$to")"
		pass "moved $from -> $to"
	else
		info "no $from"
	fi
}
move_aside "$home/.config/systemd/user" "$home/.config/systemd/user.ugos"
move_aside "$home/.local/share/systemd/timers" "$home/.local/share/systemd/timers.ugos"

# ---- 3. docker's metadata, for the rollback ----------------------------------------------------
meta=$DR_STATE_DIR/04-docker-meta.txt
if [[ -e $meta ]]; then
	info "docker metadata saved already: $(cat "$meta")"
elif [[ -d $DR_DOCKER_DATA_ROOT ]]; then
	items=()
	for i in image network containers volumes/metadata.db; do
		[[ -e $DR_DOCKER_DATA_ROOT/$i ]] && items+=("$i")
	done
	root_dir "$DR_DOCKER_META_DIR"
	tar=$DR_DOCKER_META_DIR/docker-meta-$(date +%Y%m%d-%H%M%S).tar
	run tar -C "$DR_DOCKER_DATA_ROOT" --exclude='*-json.log' -cf "$tar.tmp" "${items[@]}" || die "tar of docker's metadata failed"
	sync "$tar.tmp"
	mv "$tar.tmp" "$tar"
	sync -f "$DR_DOCKER_META_DIR"
	printf '%s %s\n' "$tar" "$(sha256sum <"$tar" | cut -d' ' -f1)" >"$meta"
	sync "$meta"
	pass "docker metadata (${items[*]}) saved: $tar ($(du -h "$tar" | cut -f1))"
else
	warn "no docker data-root at $DR_DOCKER_DATA_ROOT"
fi

# ---- 4. share roots, homes, libraries: the NAS's tmpfiles rules; consume's ACL ----------------------
# As nas-roots-* run them, per mount point.
for mp in /volume1 /volume2 /home; do
	run systemd-tmpfiles --create --prefix="$mp" "$DR_ROOTS_RULES" && pass "tmpfiles rules applied below $mp" ||
		fail "systemd-tmpfiles --prefix=$mp failed"
done
consume=$DR_CONSUME_DIR
acl=$DR_RECORDS_DIR/consume-acl-before.txt
if [[ -d $consume ]]; then
	if [[ ! -e $acl ]]; then
		getfacl --absolute-names "$consume" >"$acl.tmp" || die "getfacl $consume failed"
		sync "$acl.tmp"
		mv "$acl.tmp" "$acl"
		sync -f "$DR_RECORDS_DIR"
	fi
	run setfacl -m g:admin:rwx -d -m g:admin:rwx "$consume" && pass "$consume: ACL g:admin:rwx (and default), record $acl" ||
		fail "setfacl on $consume failed"
else
	warn "no $consume"
fi

# ---- 5. ownership: storage.nix's nas-normalize-ownership, with the NAS config's list --------------
if [[ -z $DR_NORMALIZE_SCRIPT ]]; then
	if ((skip_normalize)); then
		warn "nas.storage.normalizeOwnership.paths is empty: no normalization (--skip-normalize)"
	else
		die "nas.storage.normalizeOwnership.paths is empty in the target config: fill it (OWNERSHIP.md), or --skip-normalize"
	fi
elif ((skip_normalize)); then
	warn "normalization skipped (--skip-normalize)"
else
	run "$DR_NORMALIZE_SCRIPT" || die "nas-normalize-ownership failed (records in $DR_RECORDS_DIR)"
	pass "nas-normalize-ownership done (records: $DR_RECORDS_DIR/ownership-before-*.txt)"
fi

# ---- 6. modes: u+rwX below DR_MODE_TREES, with a record ------------------------------------------
for tree in "${DR_MODE_TREES[@]}"; do
	rec=$DR_RECORDS_DIR/modes-before-$(printf '%s' "$tree" | sha256sum | cut -c1-16)
	if [[ -e $rec.txt ]]; then
		xargs -0 -r chmod u+rwX <"$rec.paths0"
		info "$tree: modes recorded already ($rec.txt), its record applied again"
		continue
	fi
	if [[ ! -d $tree ]]; then
		info "no $tree"
		continue
	fi
	# What `chmod u+rwX` changes: no u+r or no u+w, a directory without u+x, or a non-directory
	# that is executable for someone but not its owner. Symlinks are never touched.
	find "$tree" -xdev ! -type l \( ! -perm -u=r -o ! -perm -u=w -o \( -type d ! -perm -u=x \) -o \
		\( ! -type d -perm /g=x,o=x ! -perm -u=x \) \) \
		-fprint0 "$rec.paths0.tmp" -fprintf "$rec.modes0.tmp" '%m\0%p\0' -fprintf "$rec.list.tmp" '%m %p\n'
	{
		echo "# $tree: modes before chmod u+rwX (installer step 04), $(date -Is). Mode, path:"
		echo "# revert: installer-rollback-to-ugos; by hand, five-digit modes (GNU chmod keeps a directory's setgid otherwise):"
		echo "#   while IFS= read -r -d '' m && IFS= read -r -d '' p; do chmod \"0\$(printf %04d \"\$m\")\" \"\$p\"; done < $rec.modes0"
		cat "$rec.list.tmp"
	} >"$rec.txt.tmp"
	sync "$rec.paths0.tmp" "$rec.modes0.tmp" "$rec.txt.tmp"
	mv "$rec.paths0.tmp" "$rec.paths0"
	mv "$rec.modes0.tmp" "$rec.modes0"
	mv "$rec.txt.tmp" "$rec.txt"
	rm -f "$rec.list.tmp"
	sync -f "$DR_RECORDS_DIR" # the renames too, before the first chmod
	xargs -0 -r chmod u+rwX <"$rec.paths0"
	pass "$tree: $(tr -cd '\0' <"$rec.paths0" | wc -c) entries chmod u+rwX, record $rec.txt"
done
# Which records the rollback must find: it fails if one of them is gone.
manifest=$DR_STATE_DIR/04-records.txt
{
	find "$DR_RECORDS_DIR" -maxdepth 1 \( -name 'ownership-before-*.paths0' -o -name 'modes-before-*.modes0' -o -name consume-acl-before.txt \) -printf '%f\n'
	for f in 04-roots-before.txt 04-moved.txt; do
		if [[ -e $DR_STATE_DIR/$f ]]; then printf '%s/%s\n' "${DR_STATE_DIR#"$DR_RECORDS_DIR"/}" "$f"; fi
	done
} | sort >"$manifest.tmp"
sync "$manifest.tmp"
mv "$manifest.tmp" "$manifest"
sync -f "$DR_STATE_DIR"
info "records for the rollback: $(wc -l <"$manifest") ($manifest)"

# ---- 7. checks -----------------------------------------------------------------------------------
prune=(-false)
for e in "${DR_NORMALIZE_EXCLUDE[@]}"; do prune+=(-o -path "$e"); done
if [[ -n $DR_NORMALIZE_SCRIPT ]] && ((!skip_normalize)); then
	for t in "${DR_NORMALIZE_TREES[@]}"; do
		[[ -d $t ]] || continue
		left=$(find "$t" -xdev \( "${prune[@]}" \) -prune -o -uid 0 -gid 0 -print | wc -l)
		((left == 0)) && pass "$t: no root:root entry left" || fail "$t: $left root:root entries left"
	done
fi
for tree in "${DR_MODE_TREES[@]}"; do
	[[ -d $tree ]] || continue
	left=$(find "$tree" -xdev ! -type l \( ! -perm -u=r -o ! -perm -u=w -o \( -type d ! -perm -u=x \) \) -print | wc -l)
	((left == 0)) && pass "$tree: every entry u+rw (directories u+x)" || fail "$tree: $left entries still lack u+rw"
done
while IFS=$'\t' read -r share cmd; do
	read -r -a argv <<<"$cmd"
	if "${argv[@]}" 2>/dev/null; then
		pass "nas-smb-guard accepts $share (${argv[*]:1})"
	else
		fail "nas-smb-guard refuses $share (${argv[*]:1}): that share would not connect after the boot"
	fi
done <"$DR_SMB_GUARDS"
for p in "${roots[@]}"; do
	[[ -e $p ]] || continue
	m=$(stat -c '%a %U:%G' "$p")
	[[ $m == "${want[$p]}" ]] && pass "$p: $m" || fail "$p is $m, the rules say ${want[$p]}"
	as_user "$DR_JONAA" ls "$p" >/dev/null 2>&1 && pass "jonaa can enter $p" || fail "jonaa cannot enter $p"
done
for s in "${DR_POOL1_SHARES[@]}"; do
	as_user "$DR_INGO" ls "/volume1/$s" >/dev/null 2>&1 && fail "ingo (not in admin) can enter /volume1/$s" ||
		pass "ingo (not in admin) cannot enter /volume1/$s"
done
for p in "$home/projects" "$home/documents" "$home/.config/systemd"; do
	[[ -e $p ]] || continue
	as_user "$DR_JONAA" find "$p" -maxdepth 2 >/dev/null 2>&1 && pass "jonaa can walk $p" || fail "jonaa cannot walk $p"
done
if [[ -d $consume ]]; then
	facl=$(getfacl -p "$consume" 2>/dev/null)
	grep -qx 'group:admin:rwx' <<<"$facl" && grep -qx 'default:group:admin:rwx' <<<"$facl" && ! grep -q '^mask::r-' <<<"$facl" &&
		pass "$consume: group admin rwx through the ACL, default too" || fail "$consume ACL: $(tr '\n' ' ' <<<"$facl")"
	t=$consume/.nas-cutover-acl-test.$$
	as_user "$DR_JONAA" touch "$t" 2>/dev/null && as_user "$DR_JONAA" rm "$t" && pass "jonaa:admin can create and delete in $consume" ||
		fail "jonaa:admin cannot create and delete in $consume"
fi

((${#DR_FAILS[@]} == 0)) && mark 04-done
persist_logs
assert_no_writes
