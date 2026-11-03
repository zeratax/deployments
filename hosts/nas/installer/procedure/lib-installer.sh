# shellcheck shell=bash source-path=SCRIPTDIR
# Helpers for the cutover installer's procedure, sourced by every NN-*.sh step and by
# rollback-to-ugos.sh. On top of the dry run's lib.sh (logging, PASS/FAIL, step gating with
# require_pass/DR_FORCE, md/btrfs helpers, RAM snapshots, restic comparison) and lib-image.sh
# (the system-disk image of step 01), the installer has what the dry run never needed:
#  - a write allowlist ($DR_RW_ALLOW): every physical disk and partition stays read-only (udev
#    sets it on every add/change event) except the ones a step names here, with the reason.
#    Only the md member partitions (step 02) and the system NVMe (05, the rollback) can ever
#    be on it; rw_allow refuses anything else. The udev rule consults the same list.
#  - guards that know the allowlist: dr_guard, assert_phys_ro and assert_no_writes are
#    redefined below. Writes are accounted per partition, so "only the md members were
#    written" is checked, not assumed.
#  - the hold ($DR_HOLD_DIR): whenever a reboot would not boot UGOS on pools as UGOS left them
#    (from 03's first btrfstune on; 02 and the rollback set it again in a fresh boot), the
#    dead-man and the thermal guard no longer reboot.
#  - state on pool2 ($DR_STATE_DIR, below the root-only $DR_RECORDS_DIR), which outlives this
#    RAM image: markers, logs, records.
# shellcheck source=lib.sh
. "${BASH_SOURCE[0]%/*}/lib.sh"
# shellcheck source=lib-image.sh
. "${BASH_SOURCE[0]%/*}/lib-image.sh"

# ---- write allowlist ----------------------------------------------------------------------
# Lines "<disk|part> <kernel name> <diskseq> <by-id> <step> <epoch> <reason>". A "part" entry
# also makes its disk writable: the kernel ORs a disk's read-only flag into each of its
# partitions, so a member partition can only be written with its disk RW; the disk's other
# partitions keep their own read-only flag (udev), and assert_no_writes proves nothing outside
# the member was written. The diskseq (of the disk; partitions have none) pins an entry to that
# very device: a disk that re-enumerates, under the same kernel name or not, is a new device
# and read-only again.
covered() { "$DR_RO_HELPER" covered "$1"; }

parent_of() { basename "$(readlink -f "/sys/class/block/$1/..")"; }
dseq() { # <kernel name>: the diskseq of the device's disk
	local d=$1
	[[ -e /sys/class/block/$d/partition ]] && d=$(parent_of "$d")
	cat "/sys/class/block/$d/diskseq" 2>/dev/null || echo 0
}

rw_allow() { # <disk|part> <by-id> <reason>
	local kind=$1 id=$2 why=$3 dev name seq ok=0 m disk p
	dev=$(readlink -f "$(byid "$id")")
	[[ -b $dev ]] || die "rw_allow: $id is not a block device"
	name=${dev##*/}
	seq=$(dseq "$name")
	case $kind in
	part)
		for m in "${DR_MD1_MEMBERS[@]}" "${DR_MD2_MEMBERS[@]}"; do [[ $id == "$m" ]] && ok=1; done
		;;
	disk) [[ $id == "$DR_SYSTEM_DISK" ]] && ok=1 ;;
	esac
	((ok)) || die "refusing to make $id writable: only md member partitions and the system disk ever are"
	local f
	# The active list (udev, the guard) and the boot's history (the write accounting: a device
	# written while it was allowed stays accounted for after rw_revoke).
	for f in "$DR_RW_ALLOW" "$DR_RW_ALLOW.ever"; do
		if ! grep -q "^$kind $name $seq " "$f" 2>/dev/null; then
			printf '%s %s %s %s %s %s %s\n' "$kind" "$name" "$seq" "$id" "$DR_STEP" "$(date +%s)" "$why" >>"$f"
		fi
	done
	printf '%s %s rw %s %s (%s): %s\n' "$(date '+%F %T')" "$DR_STEP" "$kind" "$id" "$name" "$why" >>"$DR_RUN/rw.log"
	if [[ $kind == part ]]; then
		disk=$(parent_of "$name")
		for p in /sys/class/block/"$disk"/"$disk"*; do
			[[ -e $p/partition && ${p##*/} != "$name" ]] || continue
			covered "${p##*/}" || blockdev --setro "/dev/${p##*/}"
		done
		blockdev --setrw "/dev/$disk"
		blockdev --setrw "$dev"
	else
		blockdev --setrw "$dev"
		for p in /sys/class/block/"$name"/"$name"*; do
			if [[ -e $p/partition ]]; then blockdev --setrw "/dev/${p##*/}"; fi
		done
	fi
	[[ $(blockdev --getro "$dev") == 0 ]] || die "$id ($name) is still read-only"
	pass "made $id ($name) writable: $why"
}

rw_revoke() { # <by-id>: off the allowlist and read-only again, partitions included
	local id=$1 dev name p disk
	dev=$(readlink -f "$(byid "$id")")
	name=${dev##*/}
	if [[ -e $DR_RW_ALLOW ]]; then
		# Replaced in one rename: udev's helper reads the list at any moment.
		awk -v id="$id" '$4 != id' "$DR_RW_ALLOW" >"$DR_RW_ALLOW.new"
		mv -f "$DR_RW_ALLOW.new" "$DR_RW_ALLOW"
	fi
	printf '%s %s ro %s (%s)\n' "$(date '+%F %T')" "$DR_STEP" "$id" "$name" >>"$DR_RUN/rw.log"
	if [[ -e /sys/class/block/$name/partition ]]; then
		blockdev --setro "$dev"
		disk=$(parent_of "$name")
		covered "$disk" || blockdev --setro "/dev/$disk"
	else
		for p in /sys/class/block/"$name"/"$name"*; do
			if [[ -e $p/partition ]]; then blockdev --setro "/dev/${p##*/}"; fi
		done
		blockdev --setro "$dev"
	fi
	pass "$id ($name) read-only again"
}

# ---- guards (replacing lib.sh's dry-run ones) ---------------------------------------------
assert_phys_ro() {
	local dev devs=() bad=()
	mapfile -t devs < <(phys_devs)
	((${#devs[@]} > 0)) || die "no physical disks found at all"
	for dev in "${devs[@]}"; do
		covered "$dev" && continue
		[[ $(blockdev --getro "/dev/$dev") == 1 ]] || bad+=("$dev")
	done
	((${#bad[@]} == 0)) || die "NOT read-only and not on the write allowlist: ${bad[*]}. Stop here and investigate (installer-status)"
}

dr_guard() {
	local d name uuid ok
	assert_phys_ro
	for d in /sys/block/md*; do
		uuid=$(mdadm --detail --export "/dev/${d##*/}" 2>/dev/null | sed -n 's/^MD_UUID=//p')
		[[ $uuid == "$DR_MD1_UUID" || $uuid == "$DR_MD2_UUID" ]] ||
			die "${d##*/} is not md1 or md2 (UUID '$uuid'): something assembled on its own"
	done
	for d in /sys/block/dm-*; do
		name=$(cat "$d/dm/name") ok=0
		[[ $name == "$(lv_dev 1 | sed 's|/dev/mapper/||')" || $name == "$(lv_dev 2 | sed 's|/dev/mapper/||')" ]] && ok=1
		[[ $name == drm-* && $(dm_target "$name") == snapshot ]] && ok=1
		((ok)) || die "unexpected device-mapper device $name"
	done
	pass "guard: every disk outside the write allowlist is read-only; only md1/md2, the two LVs and RAM snapshots exist"
}

# Per disk: writes may only have reached partitions (or a disk) that were on the allowlist at
# some point this boot ($DR_RW_ALLOW.ever). A disk's own counters include its partitions', so
# "disk minus allowlisted partitions" must be 0.
assert_no_writes() {
	local d p name s seq dirty=0 allowed total tot_w part_w ever=$DR_RW_ALLOW.ever
	while read -r d; do
		read -r -a s <"/sys/class/block/$d/stat"
		seq=$(dseq "$d")
		total=$((s[4] + s[6] + ${s[11]:-0} + ${s[13]:-0}))
		tot_w=$((s[6] + ${s[13]:-0}))
		if grep -q "^disk $d $seq " "$ever" 2>/dev/null; then
			info "/dev/$d is on the write allowlist as a whole: ${s[6]} sectors written, ${s[13]:-0} discarded since boot"
			continue
		fi
		allowed=0 part_w=0
		for p in /sys/class/block/"$d"/"$d"*; do
			[[ -e $p/partition ]] || continue
			name=${p##*/}
			read -r -a s <"$p/stat"
			if grep -q "^part $name $seq " "$ever" 2>/dev/null; then
				allowed=1
				part_w=$((part_w + s[6] + ${s[13]:-0}))
				info "/dev/$name (allowlisted): ${s[6]} sectors written since boot"
			elif ((s[4] + s[6] + ${s[11]:-0} + ${s[13]:-0} != 0)); then
				fail "/dev/$name saw writes since boot and is not on the allowlist: ios=${s[4]} sectors=${s[6]} discard_ios=${s[11]:-0} discard_sectors=${s[13]:-0}"
				dirty=1
			fi
		done
		if ((allowed)); then
			if ((tot_w != part_w)); then
				fail "/dev/$d: $((tot_w - part_w)) sectors written outside its allowlisted partition(s)"
				dirty=1
			fi
		elif ((total != 0)); then
			fail "/dev/$d saw writes since boot and is not on the allowlist (counters $total)"
			dirty=1
		fi
	done < <(phys_disks)
	((dirty == 0)) && pass "writes reached only allowlisted devices (block-layer counters)"
	if { dmesg 2>/dev/null || true; journalctl -k -b -q --no-pager -o cat 2>/dev/null || true; } |
		grep 'Trying to write to read-only block-device' >/dev/null; then
		fail "kernel log: something tried to write to a read-only block device"
	fi
}

# ---- the UGACL bit, the system disk, the hold ---------------------------------------------
# UGREEN's bit in incompat_flags. Tested as a bit, not by comparing the whole value: any other
# incompat bit a later mount adds (zstd after the burn-in, say) must not confuse the steps.
UGACL_BIT=$((1 << 62))
flags_of() { # <device>: incompat_flags as a number (dies if unreadable)
	local f
	f=$(sb_flags "$1")
	[[ $f =~ ^0x[0-9a-fA-F]+$ ]] || die "cannot read the incompat_flags of $1 ('$f')"
	printf '%d' "$f"
}
has_ugacl() { # <device>
	local f
	f=$(flags_of "$1") || die "cannot read the incompat_flags of $1"
	((f & UGACL_BIT))
}
hexflags() { printf '0x%x' "$1"; }

# Every superblock copy: btrfs keeps one at 64 KiB, 64 MiB and 256 GiB (where the device reaches
# that far). UGREEN's btrfstune also owns the last 8 bytes of each 4 KiB copy (s_ugacl_magic
# 0xBA9C6F10, s_archive_version 1): --ugacl 0 zeroes them, --ugacl 1 writes the constants back.
# The real pools' values (README) are $DR_UGACL_TAIL with $DR_FLAGS_UGACL in all three copies.
SB_OFFSETS=(65536 67108864 274877906944)
sb_copy() { # <dev> <offset>: "<incompat_flags> <last 8 bytes, hex>" of that copy; fails if it is none
	local blk=$DR_RUN/sb-copy.bin
	dd if="$1" of="$blk" bs=4096 skip=$(($2 / 4096)) count=1 iflag=direct status=none 2>/dev/null || return 1
	[[ $(head -c 72 "$blk" | tail -c 8) == _BHRfS_M ]] || return 1
	printf '0x%x %s\n' "0x$(od -An -t x8 -j 188 -N 8 "$blk" | tr -d ' \n')" "$(tail -c 8 "$blk" | od -An -t x1 | xargs)"
}
sb_copies() { # <dev>: "<offset> <incompat_flags> <tail>" per copy the device is large enough for
	local off size c
	size=$(blockdev --getsize64 "$1")
	for off in "${SB_OFFSETS[@]}"; do
		((off + 4096 <= size)) || continue
		c=$(sb_copy "$1" "$off") || c="none -"
		printf '%s %s\n' "$off" "$c"
	done
}
# Every copy of pool <n> reads <flags> and <tail>; FAILs (and returns 1) on any other copy.
sb_copies_are() { # <n> <flags> <tail> <what>
	local n=$1 want_flags=$2 want_tail=$3 what=$4 off flags tail wrong=0 count=0
	while read -r off flags tail; do
		count=$((count + 1))
		if [[ $flags == "$want_flags" && $tail == "$want_tail" ]]; then
			continue
		fi
		fail "pool$n superblock copy at $off: incompat_flags $flags, last 8 bytes '$tail'; expected $want_flags, '$want_tail' ($what)"
		wrong=1
	done < <(sb_copies "$(lv_dev "$n")")
	((count > 0)) || {
		fail "pool$n: no superblock copy readable"
		return 1
	}
	((wrong == 0)) && pass "pool$n: all $count superblock copies read $want_flags, '$want_tail' ($what)"
	((wrong == 0))
}

# The hold leaves cooling to the thermal guard, which then drives the fans itself: it needs it87
# loaded with at least one writable pwmN/pwmN_enable pair.
fan_control() { # prints the first writable pwmN it finds
	local h n
	# shellcheck disable=SC2086 # the glob is meant to expand
	for h in $DR_FAN_HWMON_GLOB; do
		for n in 1 2 3 4 5 6; do
			if [[ -w $h/pwm$n && -w $h/pwm${n}_enable ]]; then
				printf '%s/pwm%s\n' "$h" "$n"
				return 0
			fi
		done
	done
	return 1
}

# EFI_OS_INDICATIONS_BOOT_TO_FW_UI: armed while an unplanned reset would boot something that must
# not run unattended (UGOS on cleared pools from 03 until 05's rescue entry; a half-written disk
# during the rollback's dd). The firmware then stops in its setup screen; it clears the bit itself
# when it acts on it. Every planned reboot path disarms it first.
EFI_GLOBAL_GUID=8be4df61-93ca-11d2-aa0d-00e098032b8c
os_ind_file() { printf '/sys/firmware/efi/efivars/%s-%s\n' "$1" "$EFI_GLOBAL_GUID"; }
efi_u64() { # <efivarfs file>: its 8-byte value as a number, 0 if there is none
	[[ -r $1 ]] || {
		echo 0
		return 0
	}
	printf '%d\n' "0x$(tail -c +5 "$1" | od -An -t x8 -N 8 | tr -d ' \n')"
}
fw_ui_supported() { (($(efi_u64 "$(os_ind_file OsIndicationsSupported)") & 1)); }
fw_ui_armed() { (($(efi_u64 "$(os_ind_file OsIndications)") & 1)); }
os_indications_set() { # <value>: NON_VOLATILE|BOOTSERVICE_ACCESS|RUNTIME_ACCESS, the u64, one write
	local f v=$1 buf=$DR_RUN/efivar-OsIndications i
	f=$(os_ind_file OsIndications)
	if [[ -e $f ]]; then
		chattr -i "$f" 2>/dev/null || true
		rm -f "$f"
	fi
	((v != 0)) || return 0
	{
		printf '\x07\x00\x00\x00'
		for ((i = 0; i < 8; i++)); do
			# shellcheck disable=SC2059 # the escape is built on purpose
			printf "\\x$(printf %02x $(((v >> (8 * i)) & 255)))"
		done
	} >"$buf"
	cat "$buf" >"$f"
}
fw_ui_arm() { # <window>
	local cur
	if [[ ! -d /sys/firmware/efi/efivars ]] || ! fw_ui_supported; then
		warn "this firmware offers no BOOT_TO_FW_UI: an unplanned reset now boots on ($1); RUNBOOK, \"Someone at the box\""
		return 0
	fi
	cur=$(efi_u64 "$(os_ind_file OsIndications)")
	if os_indications_set $((cur | 1)) && fw_ui_armed; then
		pass "BOOT_TO_FW_UI armed: an unplanned reset stops in the firmware setup ($1)"
	else
		fail "could not set BOOT_TO_FW_UI in OsIndications ($1)"
	fi
}
fw_ui_disarm() { # <why>
	local cur
	[[ -d /sys/firmware/efi/efivars ]] && fw_ui_armed || return 0
	cur=$(efi_u64 "$(os_ind_file OsIndications)")
	if os_indications_set $((cur & ~1)) && ! fw_ui_armed; then
		pass "BOOT_TO_FW_UI cleared: the next boot is a normal one ($1)"
	else
		fail "could not clear BOOT_TO_FW_UI in OsIndications: the next boot would stop in the firmware setup"
	fi
}

# The system NVMe by the facts, before anything writes to it (05, the rollback's dd).
check_system_disk() { # <device>
	local dev=$1 name model serial size
	name=${dev##*/}
	model=$(sed 's/[[:space:]]*$//' "/sys/block/$name/device/model" 2>/dev/null || true)
	serial=$(sed 's/^[[:space:]]*//; s/[[:space:]]*$//' "/sys/block/$name/device/serial" 2>/dev/null || true)
	size=$(blockdev --getsize64 "$dev")
	[[ $model == "$DR_SYSTEM_DISK_MODEL" && $serial == "$DR_SYSTEM_DISK_SERIAL" && $size == "$DR_SYSTEM_DISK_BYTES" ]] ||
		die "$dev is model '$model', serial '$serial', $size bytes; expected $DR_SYSTEM_DISK_MODEL / $DR_SYSTEM_DISK_SERIAL / $DR_SYSTEM_DISK_BYTES"
	pass "$dev: model $model, serial $serial, $size bytes"
}

# 05 got as far as disko on the system disk: its partitions carry disko's labels. (UGOS's do
# not; 01 and the rollback go by this when no marker can be read.)
system_disk_touched() {
	local dev
	dev=$(readlink -f "$(byid "$DR_SYSTEM_DISK")") && [[ -b $dev ]] || return 1
	# No pipe: under pipefail an early-exiting grep -q could make lsblk fail and hide a match.
	grep -q '^disk-system-' <<<"$(lsblk -rno PARTLABEL "$dev" 2>/dev/null)"
}
# lib-image.sh asks before 01 images the disk: only UGOS's disk, never one 05 started on (its
# image would replace the way back with a useless one).
image_precheck() {
	if system_disk_touched; then
		die "the system disk carries disko's partitions (disk-system-*): 05 has started on it, so it is not UGOS's any more. The way back is the image 01 took before 05; never take another"
	fi
}

hold_set() { # <name> <text>
	mkdir -p "$DR_HOLD_DIR"
	printf '%s (%s)\n' "$2" "$(date '+%F %T')" >"$DR_HOLD_DIR/$1"
	info "hold $1 set: the dead-man and the thermal guard no longer reboot (installer-status shows it)"
}
hold_clear() {
	rm -f "${DR_HOLD_DIR:?}/$1"
	info "hold $1 cleared"
}
# Held whenever a reboot would not boot UGOS on pools as UGOS left them: a pool without the
# UGACL bit (a fresh boot that carries on after 03, the rescue installer), 05 under way, or a
# system disk 05 has started on. 02 and the rollback call it; 03 sets the hold itself.
hold_if_modified() {
	local n why=()
	for n in 2 1; do
		[[ -b $(lv_dev "$n") ]] || continue
		has_ugacl "$(lv_dev "$n")" || why+=("pool$n has no UGACL bit")
	done
	[[ -e $DR_RUN/05-started ]] && why+=("05 ran in this boot")
	system_disk_touched && why+=("the system disk carries disko's partitions")
	((${#why[@]})) || return 0
	hold_set pools-modified "$(printf '%s; ' "${why[@]}")a reboot would not boot UGOS on its pools: installer-rollback-to-ugos is the way back"
}

# ---- EFI, the rescue installer ----------------------------------------------------------------
LOADER_GUID=4a67b082-0a4c-41cf-b6c7-440b29bb8c4f # systemd-boot's vendor GUID
loader_var() { # <name>: a systemd-boot variable (LoaderEntryPreferred, ...), empty if unset
	local f=/sys/firmware/efi/efivars/$1-$LOADER_GUID
	[[ -r $f ]] || return 0
	# 4 bytes of attributes, then UTF-16LE; entry ids are ASCII, so dropping the NULs decodes it.
	tail -c +5 "$f" | tr -d '\0'
}
# A systemd-boot entry variable as `bootctl set-oneshot` writes one; bootctl refuses here ("Not
# booted with a supported boot loader": the installer is kexec'd) and has no verb for
# LoaderEntryPreferred. NON_VOLATILE|BOOTSERVICE_ACCESS|RUNTIME_ACCESS, then the entry id as
# UTF-16LE with its terminating NUL, in one write.
loader_var_set() { # <name> <entry id>
	local f=/sys/firmware/efi/efivars/$1-$LOADER_GUID id=$2 buf i
	[[ $id =~ ^[A-Za-z0-9._+-]+$ ]] || die "loader_var_set: '$id' is not a plain entry id"
	buf=$DR_RUN/efivar-$1
	{
		printf '\x07\x00\x00\x00'
		for ((i = 0; i < ${#id}; i++)); do printf '%s\x00' "${id:i:1}"; done
		printf '\x00\x00'
	} >"$buf"
	if [[ -e $f ]]; then
		chattr -i "$f" 2>/dev/null || true
		rm -f "$f"
	fi
	cat "$buf" >"$f" || return 1
	[[ $(loader_var "$1") == "$id" ]]
}
# 05 writes the boot entry and the rescue default as EFI variables, after the wipe. Before it:
# does this firmware take a non-volatile write after the kexec (NVRAM full or locked)? A
# scratch variable under the installer's own vendor GUID, written, read back, deleted.
efi_write_test() {
	local v=/sys/firmware/efi/efivars/NasInstallerWriteTest-8f0a5a7e-6c1b-4d55-9a3e-6e61732d696e
	if [[ -e $v ]]; then
		chattr -i "$v" 2>/dev/null || true
		rm -f "$v"
	fi
	# NON_VOLATILE|BOOTSERVICE_ACCESS|RUNTIME_ACCESS, then the data: efivarfs takes one write.
	if printf '\x07\x00\x00\x00ok' 2>"$DR_RUN/efi-write-test.txt" >"$v" && [[ $(tail -c +5 "$v") == ok ]]; then
		chattr -i "$v" 2>/dev/null || true
		if rm -f "$v" && [[ ! -e $v ]]; then
			pass "EFI variables take writes (a scratch variable written, read back and deleted)"
		else
			fail "the scratch EFI variable $v could not be deleted"
		fi
	else
		fail "writing an EFI variable failed ($(tr '\n' ' ' <"$DR_RUN/efi-write-test.txt" 2>/dev/null)): bootctl could not create the boot entry"
		rm -f "$v" 2>/dev/null || true
	fi
}
# The installer tree on pool2 whose kernel and initrd become the rescue entry: complete by its
# SHA256SUMS, and this very build (the init= of the running kernel's command line). 05 keeps it
# in $DR_TREE_KEEP (out of /volume2/tmp); before that it is where it was copied to.
init_of() { awk -v RS='[[:space:]]+' 'sub(/^init=/, "") { print; exit }' "$1"; }
rescue_tree() {
	local t
	for t in "$DR_TREE_KEEP" "$DR_TREE_DIR"; do
		[[ -s $t/SHA256SUMS && $(grep -cE '  (bzImage|initrd|cmdline)$' "$t/SHA256SUMS") == 3 ]] || continue
		(cd "$t" && grep -E '  (bzImage|initrd|cmdline)$' SHA256SUMS | sha256sum --quiet -c - >/dev/null 2>&1) || continue
		[[ $(init_of "$t/cmdline") == "$(init_of /proc/cmdline)" ]] || continue
		printf '%s\n' "$t"
		return 0
	done
	return 1
}

# ---- records and state on the pools ---------------------------------------------------------
# Root's alone (0700, in a root-owned directory nobody else can write): out of /volume2/tmp,
# which jonaa owns and his tmpfiles-clean ages out after 10 days, on UGOS and on NixOS.
root_dir() { # <path>
	local d=$1 p
	p=$(dirname "$d")
	if [[ $(stat -c %u "$p") != 0 ]] || ((0$(stat -c %a "$p") & 022)); then
		warn "$p is $(stat -c '%a %U:%G' "$p"): someone else could rename $d away"
	fi
	install -d -m 0700 -o root -g root "$d"
	chown root:root "$d"
	chmod 0700 "$d"
}
pools_mounted() { mountpoint -q /volume2 && mountpoint -q /volume1 && mountpoint -q /home; }
state_ready() { mountpoint -q /volume2 && [[ $(findmnt -n -o UUID /volume2) == "$DR_POOL2_FSUUID" ]]; }
state_init() {
	state_ready || die "pool2 is not mounted at /volume2: no place for the cutover state"
	root_dir "$DR_RECORDS_DIR"
	root_dir "$DR_STATE_DIR"
	install -d -m 0700 "$DR_STATE_DIR/logs"
}
mark() { # <name> [text]: a persistent marker on pool2 (the rollback reads them)
	state_init
	printf '%s %s\n' "$(date -Is)" "${2:-}" >"$DR_STATE_DIR/$1"
	sync "$DR_STATE_DIR/$1"
}
marked() { [[ -e $DR_STATE_DIR/$1 ]]; }
# Copy this boot's logs, records and statuses next to the markers (the RAM goes at the reboot).
persist_logs() {
	state_ready || return 0
	install -d -m 0700 "$DR_STATE_DIR/logs"
	local f
	for f in "$DR_RUN"/*.log "$DR_RUN"/*.status "$DR_RUN"/*.txt "$DR_RUN"/*.sha256 "$DR_RW_ALLOW" "$DR_RW_ALLOW.ever"; do
		[[ -f $f ]] && cp -f "$f" "$DR_STATE_DIR/logs/"
	done
	sync -f "$DR_STATE_DIR/logs" 2>/dev/null || true
}

# The pools as the NAS mounts them (storage.nix): /volume1 and /volume2 at subvolid=5, /home =
# pool1's @home. <ro|rw>: rw adds skip_balance, so a paused balance never resumes here.
pool_opts() { # <ro|rw> <subvol option>
	if [[ $1 == ro ]]; then printf 'ro,noatime,%s' "$2"; else printf 'rw,noatime,skip_balance,%s' "$2"; fi
}
mount_pool() { # <n> <mountpoint> <ro|rw> <subvol option>
	local n=$1 mp=$2 mode=$3 sv=$4 dev
	dev=$(lv_dev "$n")
	mkdir -p "$mp"
	if mountpoint -q "$mp"; then
		[[ $(findmnt -n -o SOURCE "$mp" | sed 's/\[.*//') == "$dev" ]] || die "$mp is mounted from $(findmnt -n -o SOURCE "$mp"), not $dev"
		if [[ $mode == rw && $(findmnt -n -o OPTIONS "$mp") == ro,* ]]; then
			# skip_balance again: going read-write is when a paused balance would resume.
			run mount -o remount,rw,skip_balance "$mp" || die "remounting $mp read-write failed"
		fi
	else
		run mount -t btrfs -o "$(pool_opts "$mode" "$sv")" "$dev" "$mp" || die "mounting $dev at $mp ($mode) failed"
	fi
	[[ $(findmnt -n -o UUID "$mp") == "$(sb_field "$dev" fsid)" ]] || die "$mp does not show the fs of $dev"
	pass "$mp: pool$n ($(findmnt -n -o OPTIONS "$mp" | cut -d, -f1))"
}
# Where the steps expect the pools: mounted read-write from the right LVs.
assert_pools_rw() {
	local mp n
	for mp in /volume1 /home /volume2; do
		n=1
		[[ $mp == /volume2 ]] && n=2
		mountpoint -q "$mp" || die "$mp is not mounted (step 03 mounts it)"
		[[ $(findmnt -n -o UUID "$mp") == "$(sb_field "$(lv_dev "$n")" fsid)" ]] || die "$mp is not pool$n"
		[[ $(findmnt -n -o OPTIONS "$mp") == rw,* ]] || die "$mp is not mounted read-write"
	done
	[[ $(findmnt -n -o FSROOT /home) == /@home ]] || die "/home is pool1's $(findmnt -n -o FSROOT /home), not /@home"
	[[ $(findmnt -n -o FSROOT /volume1) == / && $(findmnt -n -o FSROOT /volume2) == / ]] || die "/volume1 or /volume2 is not its pool's top level"
}

# The target system's facts, from the store paths in facts.env.
raw_image_hash() { awk '$2 == "raw" {print $1}' "$DR_RUN/01-system-disk.sha256" 2>/dev/null || true; }

# Run a command as one of the NAS users, without any capability (as the dry run's 05 did).
as_user() { # <uid:gid:groups> cmd...
	local u g gs
	IFS=: read -r u g gs <<<"$1"
	shift
	setpriv --reuid="$u" --regid="$g" --groups="$gs" --inh-caps=-all --bounding-set=-all -- "$@"
}

# Answer to a confirmation: --yes, or the operator types the expected word.
confirm() { # <word> <what>
	local answer
	[[ ${DR_YES:-0} == 1 ]] && return 0
	[[ -t 0 ]] || die "not confirmed: pass --yes (agents only after Jona approved it), or run interactively"
	read -r -p "Type '$1' to $2: " answer
	[[ $answer == "$1" ]] || die "not confirmed"
}
