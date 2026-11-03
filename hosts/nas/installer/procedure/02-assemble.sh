#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR disable=SC2015
# 02 assemble: md1 (RAID5, 4 members) and md2 (1 member) READ-WRITE, explicitly by UUID from
# their by-id members, then exactly the two LVs (production names), read-write. The first write
# of the cutover: md updates its superblocks and bitmap at every array start. Only the five
# member partitions are put on the write allowlist; every other disk and partition stays
# read-only, and the counters at the end prove where writes went. Before the assembly each
# member's md metadata is recorded (raw bytes up to the data offset, --examine,
# --examine-bitmap) for the log, and each member disk's GPT is backed up (sgdisk --backup): from
# here on the WHOLE member disks are writable (md needs the disk RW to write its partition), their
# GPT and UGREEN-PRO p1 included, and the accounting only notices a stray write at a step's end.
# Arrays must come up complete and idle: a RAID5 that starts degraded stops the cutover here.
# Then every superblock copy of both LVs is recorded (incompat_flags, UGREEN's 8-byte tail). If
# a pool has no UGACL bit any more, or the system disk carries disko's partitions (a fresh boot
# after 03 or 05, the rescue installer), the image is held from here on: a reboot would not boot
# UGOS on its pools.
#
# Usage: installer-02-assemble [--yes] [--for-rollback]
#   --yes           do not ask (agents: only after Jona approved the window)
#   --for-rollback  a fresh installer boot that only rolls back: no new image (01) needed
# (pass/warn/fail always return 0, so `cond && pass || fail` is a safe if/else: SC2015 off.)
# shellcheck source=lib-installer.sh
. "${BASH_SOURCE[0]%/*}/lib-installer.sh"
dr_init 02-assemble
for_rollback=0
while (($#)); do
	case $1 in
	--yes) DR_YES=1 ;;
	--for-rollback) for_rollback=1 ;;
	*) die "unknown argument $1" ;;
	esac
	shift
done
require_pass 00-preflight
((for_rollback)) || require_pass 01-image-system-disk
dr_guard

# Belt and braces on top of /etc/lvm/lvm.conf: never write LVM metadata, look at md devices
# only, activate exactly this LV (read-write: the LV's own permission).
lvm_conf() { # <vg/lv>
	printf '%s' "global { metadata_read_only = 1 } activation { auto_activation_volume_list = [ ] monitoring = 0 } devices { global_filter = [ \"a|^/dev/md[0-9]+\$|\", \"r|.*|\" ] use_devicesfile = 0 }"
}

if [[ ! -e /sys/block/md1 || ! -e /sys/block/md2 ]]; then
	confirm assemble "assemble md1 and md2 read-write (md writes its superblocks and bitmap)"
fi

# The member disks' partition tables, before any of them turns writable: from here on the whole
# disk of each member accepts writes (its GPT and UGREEN-PRO p1 included), and only the write
# accounting at the end of a step would notice one. `sgdisk --load-backup` puts a table back.
for id in "${DR_MD1_MEMBERS[@]}" "${DR_MD2_MEMBERS[@]}"; do
	disk=$(parent_of "$(basename "$(readlink -f "$(byid "$id")")")")
	b=$DR_RUN/02-gpt-${id%-part*}.sgdisk
	if [[ ! -s $b ]]; then
		[[ $(blockdev --getro "/dev/$disk") == 1 ]] || die "/dev/$disk is writable before its GPT backup"
		sgdisk --backup="$b" "/dev/$disk" >/dev/null || die "sgdisk --backup of /dev/$disk failed"
	fi
	sgdisk -p "/dev/$disk" >"${b%.sgdisk}.txt" 2>&1 || true
	pass "GPT of /dev/$disk (${id%-part*}) backed up: ${b##*/}, sha256 $(sha256sum <"$b" | cut -c1-16)"
done
info "for surface: scp -F /dev/null 'root@${DR_ADDRESS%/*}:$DR_RUN/02-gpt-*' ~/nas-migration/ (03 also keeps them on pool2)"

assemble() { # <n>
	local n=$1 dev uuid level ndev members=() id st action
	dev=$(md_dev "$n")
	uuid=DR_MD${n}_UUID level=DR_MD${n}_LEVEL ndev=DR_MD${n}_DEVICES
	uuid=${!uuid} level=${!level} ndev=${!ndev}
	local -n ids=DR_MD${n}_MEMBERS
	if [[ -e /sys/block/md$n ]]; then
		info "md$n already assembled; verifying it"
	else
		for id in "${ids[@]}"; do
			[[ -b $(byid "$id") ]] || die "md$n member missing: $id"
			st=$DR_RUN/02-member-$id
			if [[ ! -s $st.head ]]; then
				member_record "$id" "$st" || die "no md superblock on $id (see $st.examine)"
			fi
			grep -q "Array UUID : $uuid" "$st.examine" || die "$id is not a member of md$n ($uuid): see $st.examine"
			info "$id: md metadata recorded (0..$(cut -d' ' -f1 "$st.head") bytes, events $(sed -n 's/^ *Events : //p' "$st.examine"))"
			rw_allow part "$id" "02: member of md$n, assembled read-write"
			members+=("$(byid "$id")")
		done
		run mdadm --assemble "$dev" --uuid="$uuid" "${members[@]}" || die "mdadm --assemble md$n failed"
	fi
	udevadm settle
	[[ $(mdadm --detail --export "$dev" | sed -n 's/^MD_UUID=//p') == "$uuid" ]] &&
		pass "md$n is array $uuid" || die "md$n is not array $uuid"
	[[ $(cat "/sys/block/md$n/md/level") == "$level" ]] && pass "md$n level $level" ||
		die "md$n level is $(cat "/sys/block/md$n/md/level"), expected $level"
	[[ $(cat "/sys/block/md$n/md/raid_disks") == "$ndev" && $(cat "/sys/block/md$n/md/degraded") == 0 ]] &&
		pass "md$n has all $ndev members, not degraded" ||
		die "md$n: raid_disks=$(cat "/sys/block/md$n/md/raid_disks") degraded=$(cat "/sys/block/md$n/md/degraded"): stop, a RAID5 short of a disk is no state to cut over in"
	case $(cat "/sys/block/md$n/md/array_state") in
	clean | active | active-idle) pass "md$n array_state $(cat "/sys/block/md$n/md/array_state") (read-write)" ;;
	*) die "md$n array_state is $(cat "/sys/block/md$n/md/array_state")" ;;
	esac
	# A bitmap resync after an unclean stop is short; wait for it rather than cut over during one.
	for _ in $(seq 120); do
		action=$(cat "/sys/block/md$n/md/sync_action")
		[[ $action == idle ]] && break
		sleep 5
	done
	[[ $action == idle ]] && pass "md$n sync_action idle" || fail "md$n is still busy ($action) after 10 min"
	run mdadm --detail "$dev" || true
}
assemble 1
assemble 2

udevadm settle
dm=$(dmsetup info -c --noheadings -o name 2>/dev/null | grep -Ev '^No devices found|^drm-' | sed 's|^|/dev/mapper/|' | grep -vxF -e "$(lv_dev 1)" -e "$(lv_dev 2)" || true)
[[ -z $dm ]] && pass "nothing but our LVs on the arrays (no autoactivation)" ||
	die "something activated on its own: $dm"

activate() { # <n>
	local n=$1 vg lv dev
	vg=DR_POOL${n}_VG lv=DR_POOL${n}_LV
	vg=${!vg} lv=${!lv}
	dev=$(lv_dev "$n")
	run vgs --config "$(lvm_conf "$vg/$lv")" -o vg_name,pv_count,lv_count,vg_size,vg_free,vg_systemid "$vg" ||
		die "LVM cannot see VG $vg"
	if [[ ! -e $dev ]]; then
		run lvchange --config "$(lvm_conf "$vg/$lv")" --activate y "$vg/$lv" || die "activating $vg/$lv failed"
		udevadm settle
	fi
	[[ -b $dev ]] || die "$dev did not appear"
	[[ $(dm_target "${dev#/dev/mapper/}") == linear ]] && pass "$vg/$lv is a plain linear mapping" ||
		warn "$vg/$lv mapping: $(dmsetup table "${dev#/dev/mapper/}")"
	[[ $(blockdev --getro "$dev") == 0 ]] && pass "$vg/$lv active read-write ($dev)" || die "$dev is read-only"
	local label=DR_POOL${n}_LABEL fsuuid=DR_POOL${n}_FSUUID flags
	btrfs inspect-internal dump-super "$dev" >"$DR_RUN/02-superblock-pool$n.txt" || die "cannot read the superblock of $dev"
	[[ $(sb_field "$dev" label) == "${!label}" && $(sb_field "$dev" fsid) == "${!fsuuid}" ]] &&
		pass "pool$n: label ${!label}, fsid ${!fsuuid}" || die "pool$n is not label ${!label} / fsid ${!fsuuid}"
	flags=$(sb_flags "$dev")
	if ! has_ugacl "$dev"; then
		warn "pool$n incompat_flags $flags: the UGACL bit is cleared (an earlier 03, not rolled back)"
	elif [[ $flags == "$DR_FLAGS_UGACL" ]]; then
		pass "pool$n incompat_flags $flags (UGACL bit set, as UGOS left it)"
	else
		warn "pool$n incompat_flags $flags: the UGACL bit is set, the other bits differ from the dry run's $DR_FLAGS_UGACL"
	fi
}
activate 1
activate 2

# Every superblock copy of both pools: incompat_flags and UGREEN's 8-byte tail. 03 checks them
# before it clears anything; the rollback compares them after `--ugacl 1` with the first record
# of the cutover (03 keeps that one on pool2).
rec=$DR_RUN/02-superblock-copies.txt
for n in 1 2; do
	while read -r off flags tail; do
		printf 'pool%s %s %s %s\n' "$n" "$off" "$flags" "$tail"
		[[ $flags != none ]] || fail "pool$n: no valid superblock copy at $off"
	done < <(sb_copies "$(lv_dev "$n")")
done >"$rec"
info "superblock copies (pool, offset, incompat_flags, last 8 bytes), for surface:"
sed 's/^/      /' "$rec" >&2

# A fresh boot that carries on after 03, or the rescue installer: held from here on.
hold_if_modified
assert_no_writes
