# shellcheck shell=bash
# Shared helpers for the NAS dry-run procedure, sourced by every NN-*.sh step. The installer
# (../../installer/procedure/lib-installer.sh) sources it too and redefines the guards.
#
# Contract of every step: runs as root inside the image, is idempotent, logs to
# $DR_RUN/<step>.log (/run/dryrun for the dry run), refuses to start unless every physical
# disk is still read-only (the installer: unless it is on its write allowlist), and ends with
# a PASS/FAIL summary (also written to $DR_RUN/<step>.status).

set -Eeuo pipefail
shopt -s nullglob

: "${DR_FACTS:=/etc/dryrun/facts.env}"
# shellcheck source=/dev/null
. "$DR_FACTS"
: "${DR_NAME:=dryrun}"
: "${DR_RUN:=/run/$DR_NAME}"
DR_MNT=$DR_RUN/mnt
# shellcheck disable=SC2034 # used by the steps that source this file
DR_COW_DIR=$DR_RUN/cow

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
kmsg() { printf '%s: %s\n' "$DR_NAME" "$*" 2>/dev/null >/dev/kmsg || true; }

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
	die "prerequisite step $s has not passed (run $DR_NAME-$s first, or set DR_FORCE=1)"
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
	id="$DR_NAME-mark-$1-$(date +%s%N)"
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

# ---- checks both images' preflight runs --------------------------------------------------

# The kernel really refuses writes: the udev rule + EPERM, on a throwaway scsi_debug RAM disk.
selftest_ro() {
	local d dev='' out
	if ! modprobe scsi_debug dev_size_mb=16 num_parts=2 2>/dev/null; then
		warn "scsi_debug unavailable, skipped the write self-test"
		return 0
	fi
	udevadm settle
	for d in /sys/block/sd*; do
		if [[ $(cat "$d/device/model" 2>/dev/null) == scsi_debug* ]]; then dev=${d##*/}; fi
	done
	if [[ -z $dev ]]; then
		fail "scsi_debug loaded but no disk appeared"
	else
		for d in "$dev" "${dev}1"; do
			if [[ $(blockdev --getro "/dev/$d") == 1 ]]; then
				pass "udev rule made the new /dev/$d read-only"
			else
				fail "new /dev/$d was NOT made read-only by the udev rule"
			fi
		done
		if out=$(dd if=/dev/zero of="/dev/${dev}1" bs=4096 count=1 oflag=direct conv=notrunc 2>&1); then
			fail "write to read-only /dev/${dev}1 succeeded"
		elif grep -q 'Operation not permitted' <<<"$out"; then
			pass "kernel refuses writes to a read-only partition (EPERM)"
		else
			fail "write to /dev/${dev}1 failed, but not with EPERM: $out"
		fi
	fi
	# udev re-probes the disk after the write attempt; let it finish, detach the disk, unload.
	udevadm settle
	if [[ -n $dev && -e /sys/block/$dev/device/delete ]]; then echo 1 >"/sys/block/$dev/device/delete"; fi
	udevadm settle
	for _ in 1 2 3 4 5; do
		modprobe -r scsi_debug 2>/dev/null && break
		sleep 1
	done
	if lsmod | grep '^scsi_debug ' >/dev/null; then warn "could not unload scsi_debug (harmless: a 16 MiB RAM disk)"; fi
	udevadm settle
}

# Thermal guard running and reading every HDD; the hardware watchdog armed and pinged.
check_thermal_watchdog() {
	local age id disk wd ident last now
	if systemctl is-active --quiet "$DR_NAME-thermal-guard.service"; then
		pass "thermal guard running"
	else
		fail "thermal guard is not running"
	fi
	if [[ -r $DR_THERMAL_STATE ]]; then
		sed 's/^/      /' "$DR_THERMAL_STATE" >&2
		age=$(($(date +%s) - $(stat -c %Y "$DR_THERMAL_STATE")))
		if ((age < 3 * DR_THERMAL_INTERVAL + 10)); then
			pass "thermal guard sampled ${age}s ago"
		else
			fail "thermal guard state is ${age}s old"
		fi
		for id in "${DR_MD1_MEMBERS[@]}"; do
			disk=${id%-part*} # the guard keys disks by their by-id name
			if grep -q "^hdd $disk " "$DR_THERMAL_STATE"; then
				pass "thermal guard reads $disk"
			else
				fail "thermal guard has no temperature for $disk, it would not notice it overheating"
			fi
		done
	else
		fail "no thermal guard state yet ($DR_THERMAL_STATE)"
	fi

	wd=/sys/class/watchdog/watchdog0
	if [[ -e $wd ]]; then
		ident=$(cat "$wd/identity")
		if [[ $ident == "$DR_WATCHDOG_IDENTITY" ]]; then pass "watchdog0 is '$ident'"; else fail "watchdog0 is '$ident', expected '$DR_WATCHDOG_IDENTITY'"; fi
		if [[ $(cat "$wd/state") == active ]]; then pass "watchdog0 active, timeout $(cat "$wd/timeout")s"; else fail "watchdog0 is not active"; fi
		last=$(systemctl show -p WatchdogLastPingTimestampMonotonic --value)
		now=$(($(cut -d' ' -f1 /proc/uptime | tr -d .) * 10000))
		info "systemd: WatchdogDevice=$(systemctl show -p WatchdogDevice --value)" \
			"RuntimeWatchdogUSec=$(systemctl show -p RuntimeWatchdogUSec --value)"
		if [[ $last =~ ^[0-9]+$ ]] && ((last > 0 && now - last < 15 * 60 * 1000000)); then
			pass "systemd pinged the watchdog $(((now - last) / 1000000))s ago"
		else
			fail "systemd has not pinged the watchdog recently (last=$last)"
		fi
	else
		fail "no /dev/watchdog0: a hang would not reset the box"
	fi
	if lsmod | grep '^iTCO_wdt ' >/dev/null; then fail "iTCO_wdt is loaded (should be blacklisted)"; else pass "iTCO_wdt not loaded"; fi
}

# ---- restic: compare unchanged files with the latest snapshot on the USB disk -------------

# restic_compare <pool1 mount> <pool2 mount> [keep]: ~DR_RESTIC_SAMPLES regular files whose size
# and mtime still match the latest snapshot are restored to RAM and compared byte for byte.
# The USB disk is only ever mounted through a dm-snapshot (drm-usb), read-only: a read-only
# btrfs mount is the filesystem's promise, not something the block layer would enforce.
# "keep" leaves it mounted (the dry run's teardown removes it); otherwise it goes again. With
# DR_RESTIC_STRICT=1 (the installer's 03) a comparison that cannot run in full is a FAIL.
# Lists: $DR_RUN/<step number>-restic-{candidates,selected,include}.txt.
restic_short() { if [[ ${DR_RESTIC_STRICT:-0} == 1 ]]; then fail "$*"; else warn "$*"; fi; }
restic_compare() {
	local p1=$1 p2=$2 keep=${3:-} usb='' umnt=$DR_MNT/usb usbov=drm-usb key env subdir repo snap name label
	local pre=$DR_RUN/${DR_STEP%%-*}
	local cand=$pre-restic-candidates.txt sel=$pre-restic-selected.txt
	# The physical partition with the label (by-label may point at our overlay on a re-run).
	while read -r name label; do
		if [[ $label == "$DR_USB_LABEL" && ($name == sd* || $name == nvme*) ]]; then usb=/dev/$name; fi
	done < <(lsblk -rno NAME,LABEL)
	if [[ -z $usb ]]; then
		restic_short "no disk labelled $DR_USB_LABEL, skipped the restic comparison"
		return 0
	fi
	[[ $(blockdev --getro "$usb") == 1 ]] || die "$usb is writable"
	make_snapshot "$usbov" "$usb" "$DR_COW_MEMBER"
	mkdir -p "$umnt"
	mountpoint -q "$umnt" || run mount -t btrfs -o ro,rescue=nologreplay "/dev/mapper/$usbov" "$umnt" ||
		die "cannot mount the $DR_USB_LABEL snapshot"
	[[ $(findmnt -n -o SOURCE "$umnt") == "/dev/mapper/$usbov" ]] || die "$umnt is not the $usbov snapshot"
	key=$p2/$DR_RESTIC_KEY
	env=$p2/$DR_RESTIC_ENV
	[[ -r $key ]] || {
		restic_short "restic key $key not readable, skipped"
		return 0
	}
	subdir=$(sed -n 's/^RESTIC_REPO_SUBDIR=//p' "$env" 2>/dev/null | tr -d "\"'" | head -1 || true)
	repo=$umnt/${subdir:-$DR_RESTIC_SUBDIR}
	export RESTIC_REPOSITORY=$repo RESTIC_PASSWORD_FILE=$key RESTIC_CACHE_DIR=/var/cache/$DR_NAME-restic
	snap=$(restic --no-lock snapshots --latest 1 --json | jq -r 'max_by(.time) | .id')
	[[ -n $snap && $snap != null ]] || die "no restic snapshot found in $repo"
	info "latest snapshot $snap ($(restic --no-lock snapshots --json | jq -r --arg s "$snap" '.[] | select(.id == $s) | .time'))"

	# Regular files with glob-safe names (restore --include takes patterns), 1 KiB .. 64 MiB.
	restic --no-lock ls --json --recursive "$snap" "${DR_RESTIC_PATHS[@]}" |
		jq -r 'select((.message_type // .struct_type) == "node" and .type == "file" and .size >= 1024 and .size <= 67108864)
		  | select(.path | test("^[A-Za-z0-9._/@+=, -]+$")) | [.path, .size, .mtime] | @tsv' |
		shuf -n 2000 >"$cand"
	: >"$sel"
	local path size mtime local_path skipped=0
	while IFS=$'\t' read -r path size mtime; do
		case $path in
		/volume1/*) local_path=$p1/${path#/volume1/} ;;
		/volume2/*) local_path=$p2/${path#/volume2/} ;;
		*) continue ;;
		esac
		if [[ -f $local_path && $(stat -c %s "$local_path") == "$size" &&
			$(stat -c %Y "$local_path") == "$(date -d "$mtime" +%s)" ]]; then
			printf '%s\t%s\n' "$path" "$local_path" >>"$sel"
		else
			skipped=$((skipped + 1))
		fi
		(($(wc -l <"$sel") >= DR_RESTIC_SAMPLES)) && break
	done <"$cand"
	info "picked $(wc -l <"$sel") files ($skipped candidates changed since the snapshot)"
	(($(wc -l <"$sel") >= DR_RESTIC_SAMPLES)) || restic_short "fewer than $DR_RESTIC_SAMPLES unchanged files to compare"
	(($(wc -l <"$sel") > 0)) || return 0

	local target=$DR_RUN/restore
	rm -rf "$target"
	cut -f1 "$sel" >"$pre-restic-include.txt"
	run restic --no-lock restore "$snap" --target "$target" --include-file "$pre-restic-include.txt" ||
		die "restic restore failed"
	local ok=0 bad=0
	while IFS=$'\t' read -r path local_path; do
		if [[ $(sha256sum <"$target$path" | cut -d' ' -f1) == $(sha256sum <"$local_path" | cut -d' ' -f1) ]]; then
			ok=$((ok + 1))
		else
			bad=$((bad + 1))
			fail "content differs from restic: $path"
		fi
	done <"$sel"
	((bad == 0)) && pass "all $ok sampled files match the restic snapshot byte for byte"
	rm -rf "$target"
	# Done with the backup disk: unmount it and drop its snapshot again (unless "keep").
	if [[ $keep != keep ]]; then
		run umount "$umnt" || true
		remove_snapshot "$usbov"
	fi
}
