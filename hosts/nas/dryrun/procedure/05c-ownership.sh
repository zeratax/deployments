#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR disable=SC2015
# 05c ownership inventory. UGOS Samba ran `admin users = @admin`, so admins' SMB writes were
# done as uid 0, and the real POSIX modes were hidden behind UGACL until the flag was cleared.
# List everything in the shares and homes that is owned by uid 0 or not u+rw for its owner,
# because the cutover's chown/chmod step depends on it. Also record the real stat and xattrs
# of the paths that matter to Samba, sshd StrictModes and user@1000.
#
# Read-only, on the overlay mounts. The first run starts the finds in the background (unit
# dryrun-inventory), one tree after the other, each time-boxed, into zstd files under
# /run/dryrun/05c/. Later runs only report progress and, once it is done, the summary.
# Numeric uid:gid throughout: these are UGOS's ids, and this image has no such users.
#
# Usage: dryrun-05c-ownership [--restart] [--tree-timebox 30m] [--timebox 2h]
#   --restart        throw the lists away and start over (e.g. with longer time boxes)
#   --tree-timebox   per tree, coreutils `timeout` syntax (default DR_INVENTORY_TREE_TIMEBOX)
#   --timebox        whole inventory, systemd syntax (default DR_INVENTORY_TIMEBOX)
# (pass/warn/fail always return 0, so `cond && pass || fail` is a safe if/else: SC2015 off.)
# shellcheck source=lib.sh
. "${BASH_SOURCE[0]%/*}/lib.sh"
inv=$DR_RUN/05c

tree_name() { printf 'pool%s-%s\n' "${1%%:*}" "$(tr '/' '_' <<<"${1#*:}")"; }
tree_path() { printf '%s/%s\n' "$(mnt_dir "${1%%:*}")" "${1#*:}"; }

# ---- background worker (started by the main invocation through systemd-run) -----------
if [[ ${1:-} == --worker ]]; then
	tree_box=$2
	dr_init 05c-inventory-worker
	mkdir -p "$inv"
	for t in "${DR_INVENTORY_TREES[@]}"; do
		name=$(tree_name "$t") src=$(tree_path "$t")
		st=$inv/$name.status
		if [[ ! -d $src ]]; then
			echo "missing" >"$st"
			continue
		fi
		info "inventory of $src (time box $tree_box)"
		echo "running since $(date '+%T')" >"$st"
		start=$(date +%s) rc=0
		# No -xdev: every btrfs subvolume has its own st_dev, so -xdev would skip the homes.
		timeout "$tree_box" find "$src" \( -uid 0 -o ! -perm -u+rw \) \
			-printf '%U:%G %m %y %P\n' 2>"$inv/$name.err" | zstd -q -T2 -f -o "$inv/$name.txt.zst" || rc=$?
		case $rc in
		0) state="done" ;;
		124) state=timeout ;;
		*) state=partial ;;
		esac
		printf '%s rc=%s seconds=%s entries=%s\n' "$state" "$rc" "$(($(date +%s) - start))" \
			"$(zstd -dc "$inv/$name.txt.zst" 2>/dev/null | wc -l)" >"$st"
		info "$name: $(cat "$st")"
	done
	exit 0
fi

restart=0 tree_box=$DR_INVENTORY_TREE_TIMEBOX box=$DR_INVENTORY_TIMEBOX
while (($#)); do
	case $1 in
	--restart) restart=1 ;;
	--tree-timebox)
		tree_box=$2
		shift
		;;
	--timebox)
		box=$2
		shift
		;;
	*) die "unknown argument $1" ;;
	esac
	shift
done

dr_init 05c-ownership
require_pass 05-mount-verify
dr_guard
for n in 1 2; do mountpoint -q "$(mnt_dir "$n")" || mount_ov "$n" "$RO_OPTS"; done
mkdir -p "$inv"

# ---- start the background inventory once (again only with --restart) -------------------
if ((restart)); then
	systemctl stop dryrun-inventory.service 2>/dev/null || true
	rm -f "$inv"/* "$inv"/.started
fi
if systemctl is-active --quiet dryrun-inventory.service; then
	info "inventory is running (journalctl -u dryrun-inventory)"
elif [[ ! -e $inv/.started ]]; then
	systemctl reset-failed dryrun-inventory.service 2>/dev/null || true
	run systemd-run --unit=dryrun-inventory --description="dry run: ownership inventory" \
		-p RuntimeMaxSec="$box" -p Nice=10 \
		"$(command -v dryrun-05c-ownership)" --worker "$tree_box"
	date '+%F %T' >"$inv/.started"
	pass "inventory started in the background (per tree $tree_box, overall $box)"
fi

# ---- the paths that matter, as the stock kernel sees them --------------------------------
key=$DR_RUN/05c-key-paths.txt
{
	echo "# share roots before 05's rw test (mode, uid:gid, path)"
	cat "$DR_RUN/05-share-roots.txt" 2>/dev/null || echo "(05 did not record them)"
	echo "# homes and the paths sshd StrictModes, user@1000 and Samba care about"
	for h in "${DR_HOMES[@]}"; do
		home=$(mnt_dir 1)/$h
		for p in "" "${DR_HOME_KEY_PATHS[@]}"; do
			stat -c '%a %A %u:%g %n' "$home${p:+/$p}" 2>/dev/null || echo "missing $home${p:+/$p}"
		done
	done
	stat -c '%a %A %u:%g %n' "$(mnt_dir 1)/Paperless/consume" 2>/dev/null || echo "missing Paperless/consume"
	echo "# #recycle roots"
	for t in "${DR_INVENTORY_TREES[@]}" "${DR_HOMES[@]/#/1:}"; do
		r=$(tree_path "$t")/#recycle
		if [[ -d $r ]]; then stat -c '%a %A %u:%g %n' "$r"; fi
	done
	echo "# xattrs of the homes (system.ugacl_self is inert now)"
	for h in "${DR_HOMES[@]}"; do
		getfattr --absolute-names -d -m - "$(mnt_dir 1)/$h" 2>&1 || true
	done
} >"$key"
sed 's/^/      /' "$key" >&2
pass "real stat and xattrs of the key paths recorded in $key"

# ---- progress and, once complete, the summary --------------------------------------------
running=0
systemctl is-active --quiet dryrun-inventory.service && running=1
# Top 15 lines of a count; `|| true` because head closing early makes sort die of SIGPIPE.
top() { sort | uniq -c | sort -rn | head -15 || true; }
summary=$DR_RUN/05c-summary.txt
: >"$summary"
for t in "${DR_INVENTORY_TREES[@]}"; do
	name=$(tree_name "$t")
	st=$(cat "$inv/$name.status" 2>/dev/null || echo "pending")
	if ((!running)) && [[ $st == running* ]]; then st="killed by the overall time box ($st)"; fi
	info "$name: $st"
	[[ $st == done* || $st == timeout* || $st == partial* || $st == killed* ]] || continue
	[[ $st == done* ]] || warn "$name: incomplete list ($st; errors in $inv/$name.err)"
	{
		echo "== $name ($(tree_path "$t")): $st"
		echo "-- by uid:gid mode type"
		{ zstd -dc "$inv/$name.txt.zst" 2>/dev/null || true; } | awk '{ print $1, $2, $3 }' | top
		echo "-- by first-level directory"
		{ zstd -dc "$inv/$name.txt.zst" 2>/dev/null || true; } |
			awk '{ $1 = $2 = $3 = ""; sub(/^ +/, ""); split($0, p, "/"); print (p[1] == "" ? "." : p[1]) }' | top
	} >>"$summary"
done
if ((running)); then
	info "inventory still running: run dryrun-05c-ownership again later for the summary"
else
	sed 's/^/      /' "$summary" >&2
	pass "inventory summary in $summary, full lists in $inv/*.txt.zst"
fi
assert_no_writes
