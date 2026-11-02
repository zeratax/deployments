# shellcheck shell=bash
# Shared helpers for the NAS dry-run procedure, sourced by every NN-*.sh step.
#
# Contract of every step: runs as root inside the dry-run image, is idempotent, logs to
# /run/dryrun/<step>.log, refuses to start unless every physical disk is still read-only,
# and ends with a PASS/FAIL summary (also written to /run/dryrun/<step>.status).

set -Eeuo pipefail
shopt -s nullglob

DR_RUN=/run/dryrun
DR_MNT=$DR_RUN/mnt
# shellcheck disable=SC2034 # used by the steps that source this file
DR_COW_DIR=$DR_RUN/cow
: "${DR_FACTS:=/etc/dryrun/facts.env}"
# shellcheck source=/dev/null
. "$DR_FACTS"

DR_STEP=
DR_LOG=
DR_TEE_PID=
DR_PASSES=0
DR_WARNS=()
DR_FAILS=()

log() { printf '%s %s\n' "$(date '+%F %T')" "$*" >&2; }
info() { log "INFO  $*"; }
pass() {
	DR_PASSES=$((DR_PASSES + 1))
	log "PASS  $*"
}
warn() {
	DR_WARNS+=("$*")
	log "WARN  $*"
}
fail() {
	DR_FAILS+=("$*")
	log "FAIL  $*"
}
die() {
	fail "$*"
	exit 1
}
kmsg() { printf 'dryrun: %s\n' "$*" 2>/dev/null >/dev/kmsg || true; }

# Run a command with its output indented into the log. Returns the command's status.
run() {
	log "+ $*"
	local rc=0
	"$@" 2>&1 | sed 's/^/      | /' >&2 || rc=$?
	return "$rc"
}

# Only report failures of the step's own shell; failures inside $(...) are handled by callers.
dr__on_err() {
	((BASH_SUBSHELL == 0)) || return 0
	log "ERROR line $1: $2"
}

dr__finish() {
	local rc=$? result=PASS w
	trap - ERR
	set +e
	# A step may define dr_finally: it runs on every exit, die included, before the summary.
	if declare -F dr_finally >/dev/null; then dr_finally; fi
	if ((rc != 0 && ${#DR_FAILS[@]} == 0)); then
		DR_FAILS+=("aborted with exit code $rc (see the ERROR line above)")
	fi
	((${#DR_FAILS[@]} == 0)) || result=FAIL
	{
		echo "----- $DR_STEP summary -----"
		echo "passed checks: $DR_PASSES, warnings: ${#DR_WARNS[@]}, failures: ${#DR_FAILS[@]}"
		for w in "${DR_WARNS[@]}"; do echo "  WARN $w"; done
		for w in "${DR_FAILS[@]}"; do echo "  FAIL $w"; done
		echo "RESULT: $DR_STEP $result  (log: $DR_LOG)"
	} >&2
	printf '%s %s\n' "$result" "$(date '+%F %T')" >"$DR_RUN/$DR_STEP.status"
	kmsg "step $DR_STEP end: $result"
	# Let tee drain before the shell prompt comes back (stdout may point at it as well).
	exec 1>&- 2>&-
	[[ -z $DR_TEE_PID ]] || wait "$DR_TEE_PID" 2>/dev/null
	if [[ $result == PASS ]]; then exit 0; fi
	exit 1
}

# dr_init <step> [stream]: "stream" keeps stdout free for data (step 08's pull mode).
dr_init() {
	DR_STEP=$1
	if ((EUID != 0)); then
		echo "$DR_STEP: run as root" >&2
		exit 1
	fi
	mkdir -p "$DR_RUN" "$DR_MNT"
	DR_LOG=$DR_RUN/$DR_STEP.log
	exec 2> >(tee -a "$DR_LOG" >&2)
	DR_TEE_PID=$!
	[[ ${2:-} == stream ]] || exec 1>&2
	trap 'dr__on_err $LINENO "$BASH_COMMAND"' ERR
	trap dr__finish EXIT
	log "===== $DR_STEP start on $(uname -n), kernel $(uname -r), uptime $(cut -d' ' -f1 /proc/uptime)s ====="
	kmsg "step $DR_STEP start"
}

# Refuse to run unless an earlier step passed. DR_FORCE=1 overrides (on your own head).
require_pass() {
	local s=$1 st=$DR_RUN/$1.status
	if [[ -r $st && $(cut -d' ' -f1 "$st") == PASS ]]; then return 0; fi
	if [[ ${DR_FORCE:-0} == 1 ]]; then
		warn "prerequisite $s has not passed; continuing because DR_FORCE=1"
		return 0
	fi
	die "prerequisite step $s has not passed (run dryrun-$s first, or set DR_FORCE=1)"
}

# ---- physical disks ---------------------------------------------------------------------

# Whole physical disks (sd*, nvme*n*), excluding the scsi_debug RAM disk of the RO self-test.
phys_disks() {
	local d model
	for d in /sys/block/sd* /sys/block/nvme*n*; do
		model=$(cat "$d/device/model" 2>/dev/null || true)
		[[ $model == scsi_debug* ]] && continue
		printf '%s\n' "${d##*/}"
	done
}

# Physical disks and all of their partitions.
phys_devs() {
	local d p
	while read -r d; do
		printf '%s\n' "$d"
		for p in /sys/block/"$d"/"$d"*; do
			if [[ -e $p/partition ]]; then printf '%s\n' "${p##*/}"; fi
		done
	done < <(phys_disks)
}

assert_phys_ro() {
	local dev devs=() bad=()
	mapfile -t devs < <(phys_devs)
	((${#devs[@]} > 0)) || die "no physical disks found at all"
	for dev in "${devs[@]}"; do
		[[ $(blockdev --getro "/dev/$dev") == 1 ]] || bad+=("$dev")
	done
	((${#bad[@]} == 0)) || die "NOT read-only: ${bad[*]}. Stop here and run: systemctl reboot"
}

# "<dev> <write ios> <write sectors> <discard ios> <discard sectors>" for every physical
# device; any write that reaches a disk driver shows up here.
write_counters() {
	local dev s
	while read -r dev; do
		read -r -a s <"/sys/class/block/$dev/stat"
		printf '%s %s %s %s %s\n' "$dev" "${s[4]}" "${s[6]}" "${s[11]:-0}" "${s[13]:-0}"
	done < <(phys_devs)
}

# Fail on any physical device whose counters moved away from zero.
assert_no_writes() {
	local dev wios wsec dios dsec dirty=0
	while read -r dev wios wsec dios dsec; do
		if ((wios + wsec + dios + dsec != 0)); then
			fail "/dev/$dev saw writes since boot: ios=$wios sectors=$wsec discard_ios=$dios discard_sectors=$dsec"
			dirty=1
		fi
	done < <(write_counters)
	((dirty == 0)) && pass "no write or discard reached any physical disk since boot (block-layer counters all 0)"
	# The kernel warns once per device. The journal keeps the whole boot's kernel log (the ring
	# buffer rotates within hours); dmesg covers the last moments journald has not read yet.
	if { dmesg 2>/dev/null || true; journalctl -k -b -q --no-pager -o cat 2>/dev/null || true; } |
		grep 'Trying to write to read-only block-device' >/dev/null; then
		fail "kernel log: something tried to write to a read-only block device"
	fi
}

# Print the counters themselves, e.g. on the way out of a step that died.
show_write_counters() {
	info "physical-disk counters (dev write_ios write_sectors discard_ios discard_sectors):"
	write_counters | sed 's/^/      /' >&2
}

byid() { printf '/dev/disk/by-id/%s\n' "$1"; }

# ---- md / LVM / overlays ----------------------------------------------------------------

md_dev() { printf '/dev/md%s\n' "$1"; }
lv_dev() { # <1|2>
	local vg lv
	vg=DR_POOL$1_VG lv=DR_POOL$1_LV
	printf '/dev/mapper/%s-%s\n' "${!vg}" "${!lv}"
}
ov_name() { printf 'pool%sov\n' "$1"; }
ov_dev() { printf '/dev/mapper/pool%sov\n' "$1"; }
mnt_dir() { printf '%s/pool%s\n' "$DR_MNT" "$1"; }

dm_exists() { dmsetup info "$1" >/dev/null 2>&1; }
dm_target() { dmsetup table "$1" 2>/dev/null | awk 'NR==1{print $3}'; }

# dm name of the overlay md assembles from instead of the raw member partition <by-id>.
# md rewrites its write-intent bitmap superblock on every member at every array start, even
# with --readonly (md-bitmap.c: bitmap_load -> bitmap_update_sb), and the block layer only
# warns about writes from md/dm to read-only devices. The member overlays take those writes.
member_ov() { printf 'drm-%s\n' "$1"; }

# What md keeps outside the array data of member <by-id>: bytes 0..data_offset (superblock,
# write-intent bitmap, bad-block log), hashed with O_DIRECT after dropping the page cache,
# plus `mdadm --examine` and `--examine-bitmap`. Files: <prefix>.{examine,bitmap,head}.
member_record() { # <by-id> <prefix>
	local dev off
	dev=$(byid "$1")
	blockdev --flushbufs "$dev"
	mdadm --examine "$dev" >"$2.examine" 2>&1 || true
	{ mdadm --examine-bitmap "$dev" 2>&1 || echo "(mdadm --examine-bitmap exited $?)"; } >"$2.bitmap"
	off=$(sed -n 's/^ *Data Offset : \([0-9]*\) sectors.*/\1/p' "$2.examine")
	[[ $off =~ ^[0-9]+$ ]] || return 1
	printf '%s %s\n' $((off * 512)) "$(hash_region "$dev" 0 $((off * 512)))" >"$2.head"
}

# Size-capped tmpfs that holds every COW file, so a runaway COW can never eat the system's RAM.
# It must fit every COW at its nominal size: if the tmpfs filled up first, the snapshot would
# get a write error and turn invalid instead of reporting itself full.
cow_tmpfs() {
	local need cap
	need=$(($(numfmt --from=iec "$DR_COW_POOL1") + $(numfmt --from=iec "$DR_COW_POOL2") +
		(${#DR_MD1_MEMBERS[@]} + ${#DR_MD2_MEMBERS[@]} + 1) * $(numfmt --from=iec "$DR_COW_MEMBER")))
	cap=$(numfmt --from=iec "$DR_COW_TMPFS")
	((cap >= need)) || die "COW tmpfs cap $DR_COW_TMPFS < the $(numfmt --to=iec "$need") its COWs can grow to"
	mkdir -p "$DR_COW_DIR"
	if ! mountpoint -q "$DR_COW_DIR"; then
		run mount -t tmpfs -o "size=$DR_COW_TMPFS,mode=0700" dryrun-cow "$DR_COW_DIR"
	fi
}

# Non-persistent dm-snapshot <name> of read-only <origin>, 4 KiB chunks: reads fall through
# to the origin (opened read-only by the target), writes land in a sparse COW file in RAM.
make_snapshot() { # <name> <origin> <cow size>
	local name=$1 origin=$2 cow=$DR_COW_DIR/$1.cow loop
	dm_exists "$name" && return 0
	[[ $(blockdev --getro "$origin") == 1 ]] || die "origin $origin is writable"
	cow_tmpfs
	[[ -e $cow ]] || truncate -s "$3" "$cow"
	loop=$(losetup --list --noheadings --output NAME --associated "$cow" | head -1 || true)
	[[ -n $loop ]] || loop=$(losetup --find --show "$cow")
	run dmsetup create "$name" --table "0 $(blockdev --getsz "$origin") snapshot $origin $loop N 8" ||
		die "dmsetup create $name failed"
	udevadm settle
}

# Remove a snapshot made by make_snapshot, its loop device and its COW file.
remove_snapshot() { # <name>
	local name=$1 cow=$DR_COW_DIR/$1.cow loop
	if dm_exists "$name"; then
		[[ $(dm_target "$name") == snapshot ]] || die "$name is not a snapshot, not touching it"
		info "$name: COW in use at removal: $(dmsetup status "$name" | cut -d' ' -f4-)"
		run dmsetup remove "$name" || die "dmsetup remove $name failed"
	fi
	if [[ -e $cow ]]; then
		while read -r loop; do run losetup -d "$loop"; done < <(losetup --list --noheadings --output NAME --associated "$cow")
		rm -f "$cow"
	fi
	if dm_exists "$name"; then fail "$name still exists"; fi
}

# The overlay must be a dm "snapshot" whose origin is the pool's (read-only) LV. Anything
# else is never handed to btrfstune or mounted read-write.
assert_overlay() {
	local n=$1 name origin
	name=$(ov_name "$n")
	origin=$(lv_dev "$n")
	[[ $(dm_target "$name") == snapshot ]] || die "$name is not a dm-snapshot"
	dmsetup deps -o devname "$name" | grep "(${origin#/dev/mapper/})" >/dev/null ||
		die "$name is not stacked on $origin"
	[[ $(blockdev --getro "$origin") == 1 ]] || die "origin $origin is not read-only"
}

# Safety net run at the start of every step: physical disks, md arrays and LVs must all
# still be read-only; only our snapshot overlays (members, pools) may be writable.
dr_guard() {
	local d name
	assert_phys_ro
	for d in /sys/block/md*; do
		[[ $(cat "$d/md/array_state" 2>/dev/null) == readonly ]] ||
			die "${d##*/} is not in readonly state ($(cat "$d/md/array_state" 2>/dev/null))"
		[[ $(blockdev --getro "/dev/${d##*/}") == 1 ]] || die "/dev/${d##*/} is writable"
	done
	for d in /sys/block/dm-*; do
		name=$(cat "$d/dm/name")
		case $name in
		pool1ov | pool2ov | drm-*) [[ $(dm_target "$name") == snapshot ]] || die "$name is not a snapshot" ;;
		*) [[ $(blockdev --getro "/dev/mapper/$name") == 1 ]] || die "dm device $name is writable" ;;
		esac
	done
	pass "guard: physical disks, md arrays and LVs are read-only"
}

# ---- btrfs ------------------------------------------------------------------------------

# (The awk programs read to the end on purpose: exiting early would kill the producer with
# SIGPIPE, and pipefail would turn that into a failure.)
sb_field() { btrfs inspect-internal dump-super "$1" | awk -v k="$2" '!found && $1 == k { print $2; found = 1 }'; }
sb_flags() { sb_field "$1" incompat_flags; }

# Flags of the qgroup status item (e.g. "ON|INCONSISTENT"); empty when quotas are off.
qgroup_flags() {
	{ btrfs inspect-internal dump-tree -t quota "$1" 2>/dev/null || true; } |
		awk '!found && /QGROUP_STATUS/ { getline; for (i = 1; i < NF; i++) if ($i == "flags") { print $(i + 1); found = 1 } }'
}

# A read-write mount resumes a qgroup rescan the fs was in the middle of (open_ctree ->
# btrfs_qgroup_rescan_resume), i.e. hours of metadata reads on pool1. We never rescan, so no
# rw mount while the RESCAN flag is set.
rescan_pending() { [[ $(qgroup_flags "$(ov_dev "$1")") == *RESCAN* ]]; }

# Mount pool <n>'s overlay at its dry-run mount point with <options>, replacing any mount
# there, and make sure the kernel really took the overlay (it has its origin's fsid).
mount_ov() { # <n> <options>
	local n=$1 opts=$2 mp
	mp=$(mnt_dir "$n")
	assert_overlay "$n"
	if [[ $opts == rw* ]] && rescan_pending "$n"; then
		die "pool$n has a qgroup rescan pending; a rw mount would resume it"
	fi
	mkdir -p "$mp"
	if mountpoint -q "$mp"; then umount "$mp"; fi
	run mount -t btrfs -o "$opts" "$(ov_dev "$n")" "$mp" || die "mounting pool$n overlay ($opts) failed"
	if [[ $(findmnt -n -o SOURCE "$mp") != "$(ov_dev "$n")" ]]; then
		die "pool$n mount source is $(findmnt -n -o SOURCE "$mp"), not the overlay"
	fi
	pass "pool$n mounted from $(ov_dev "$n") ($opts)"
}
# shellcheck disable=SC2034 # used by the steps that source this file
RO_OPTS=ro,rescue=nologreplay,subvolid=5
# shellcheck disable=SC2034
RW_OPTS=rw,noatime,skip_balance,subvolid=5

# Refuse while a background job reads the overlay mounts we are about to change.
assert_no_background() {
	local u
	for u in dryrun-check-pool1 dryrun-inventory; do
		if systemctl is-active --quiet "$u.service"; then
			die "$u is still running; wait for it (dryrun-status) or: systemctl stop $u"
		fi
	done
}

# `btrfs check --readonly [args] <pool n overlay>` as transient unit dryrun-check-pool<n>,
# capped by MemoryMax (the COWs live in the same RAM) and RuntimeMaxSec. Output lands in
# $DR_RUN/04-check-pool<n>.log, the exit code in .rc, or "killed (<systemd result>)" if the
# cap stopped it. "wait" blocks until it is done; "background" returns at once.
check_unit() { # <n> <wait|background> <RuntimeMaxSec> <MemoryMax> <Nice> [btrfs check args...]
	local n=$1 mode=$2 box=$3 mem=$4 nice=$5 unit=dryrun-check-pool$1 log rc args
	shift 5
	log=$DR_RUN/04-check-pool$n.log rc=$DR_RUN/04-check-pool$n.rc
	rm -f "$rc"
	systemctl reset-failed "$unit.service" 2>/dev/null || true
	args=(--unit="$unit" --description="dry run: btrfs check of pool${n}ov"
		-p RuntimeMaxSec="$box" -p MemoryMax="$mem" -p MemorySwapMax=0 -p Nice="$nice")
	[[ $mode == wait ]] && args+=(--wait --quiet)
	run systemd-run "${args[@]}" "$(command -v bash)" -c \
		"$(command -v btrfs) check --readonly $* $(ov_dev "$n") >$log 2>&1; echo \$? >$rc" || true
	if [[ $mode == wait && ! -s $rc ]]; then
		echo "killed ($(systemctl show -p Result --value "$unit.service" 2>/dev/null || echo unknown))" >"$rc"
	fi
}

# sha256 of <len> bytes at <offset> (multiples of the logical block size), read with O_DIRECT.
hash_region() {
	dd if="$1" iflag=direct,skip_bytes,count_bytes skip="$2" count="$3" bs=1M status=none |
		sha256sum | cut -d' ' -f1
}

# ---- kernel log ---------------------------------------------------------------------------

# Write a unique marker into the kernel log and print it; klog_since prints everything after.
klog_mark() {
	local id
	id="dryrun-mark-$1-$(date +%s%N)"
	kmsg "$id"
	printf '%s\n' "$id"
}
klog_since() { dmesg | sed -n "/$1/,\$p" | tail -n +2; }

# Classify btrfs kernel messages: anything that smells of corruption fails the step; the
# rest (qgroup, temp-fsid, unknown items, ugacl) is recorded for review.
classify_klog() { # <marker> <outfile>
	local lines bad note
	lines=$(klog_since "$1")
	printf '%s\n' "$lines" >"$2"
	bad=$(grep -Ei 'corrupt|csum failed|checksum (error|mismatch)|bad tree block|transid verify failed|level verify failed|BTRFS (error|critical)|I/O error|IO failure|read error|failed to read' <<<"$lines" || true)
	note=$(grep -Ei 'qgroup|quota|unknown|unsupported|ugacl|temp-fsid|warning' <<<"$lines" | grep -Eiv 'corrupt|csum' || true)
	if [[ -n $bad ]]; then
		fail "kernel reported btrfs problems (see $2):"
		printf '%s\n' "$bad" | sed 's/^/      ! /' >&2
	else
		pass "no corruption/csum/IO errors in the kernel log"
	fi
	if [[ -n $note ]]; then
		warn "noteworthy kernel messages (recorded, not fatal; see $2)"
		printf '%s\n' "$note" | sed 's/^/      ~ /' >&2
	fi
}
