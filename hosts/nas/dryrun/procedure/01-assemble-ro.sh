#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR disable=SC2015
# 01 assemble read-only: md1 and md2 explicitly by UUID, `--readonly`, then exactly the two
# LVs, activated read-only. md does not run on the raw member partitions: each member gets a
# dm-snapshot in RAM first, because md rewrites its bitmap superblock on every member at every
# start, read-only or not (found by the VM test: 1 sector per HDD). First records, per member,
# the raw bytes before the data area (superblock, bitmap; O_DIRECT) with `mdadm --examine` and
# `--examine-bitmap`, and the PV metadata areas, so 09 can prove none of them changed.
# (pass/warn/fail always return 0, so `cond && pass || fail` is a safe if/else: SC2015 off.)
# shellcheck source=lib.sh
. "${BASH_SOURCE[0]%/*}/lib.sh"
dr_init 01-assemble-ro
require_pass 00-preflight
dr_guard

# Belt and braces on top of /etc/lvm/lvm.conf: never write metadata, activate only these LVs,
# read-only, and only ever look at md devices.
lvm_conf() { # <vg/lv>
	printf '%s' "global { metadata_read_only = 1 } activation { read_only_volume_list = [ \"$1\" ] auto_activation_volume_list = [ ] monitoring = 0 } devices { global_filter = [ \"a|^/dev/md[0-9]+\$|\", \"r|.*|\" ] use_devicesfile = 0 }"
}

assemble() { # <n>
	local n=$1 dev uuid level ndev members=() id st
	dev=$(md_dev "$n")
	uuid=DR_MD${n}_UUID level=DR_MD${n}_LEVEL ndev=DR_MD${n}_DEVICES
	uuid=${!uuid} level=${!level} ndev=${!ndev}
	local -n ids=DR_MD${n}_MEMBERS
	for id in "${ids[@]}"; do
		[[ -b $(byid "$id") ]] || die "md$n member missing: $id"
		[[ $(blockdev --getro "$(byid "$id")") == 1 ]] || die "md$n member $id is writable"
		# md's on-disk metadata exactly as UGOS left it; recorded once, compared by 09.
		st=$DR_RUN/01-member-$id
		if [[ ! -s $st.head ]]; then
			member_record "$id" "$st" || die "no md data offset for $id (see $st.examine)"
			info "$id: md metadata recorded (0..$(cut -d' ' -f1 "$st.head") bytes, events $(sed -n 's/^ *Events : //p' "$st.examine"))"
		fi
		make_snapshot "$(member_ov "$id")" "$(byid "$id")" "$DR_COW_MEMBER"
		[[ $(dm_target "$(member_ov "$id")") == snapshot ]] || die "$(member_ov "$id") is not a snapshot"
		members+=("/dev/mapper/$(member_ov "$id")")
	done
	pass "md$n members overlaid: ${members[*]}"

	if [[ -e /sys/block/md$n ]]; then
		info "md$n already assembled; verifying it"
	else
		run mdadm --assemble --readonly "$dev" --uuid="$uuid" "${members[@]}" ||
			die "mdadm --assemble --readonly md$n failed"
	fi
	udevadm settle
	[[ $(mdadm --detail --export "$dev" | sed -n 's/^MD_UUID=//p') == "$uuid" ]] &&
		pass "md$n is array $uuid" || die "md$n is not array $uuid"
	[[ $(cat "/sys/block/md$n/md/array_state") == readonly ]] && pass "md$n array_state=readonly" ||
		die "md$n is $(cat "/sys/block/md$n/md/array_state"), not readonly"
	[[ $(blockdev --getro "$dev") == 1 ]] || run blockdev --setro "$dev"
	[[ $(blockdev --getro "$dev") == 1 ]] && pass "$dev is read-only at the block layer" || die "$dev is writable"
	[[ $(cat "/sys/block/md$n/md/level") == "$level" ]] && pass "md$n level $level" ||
		fail "md$n level is $(cat "/sys/block/md$n/md/level"), expected $level"
	[[ $(cat "/sys/block/md$n/md/raid_disks") == "$ndev" && $(cat "/sys/block/md$n/md/degraded") == 0 ]] &&
		pass "md$n has all $ndev members, not degraded" ||
		fail "md$n: raid_disks=$(cat "/sys/block/md$n/md/raid_disks") degraded=$(cat "/sys/block/md$n/md/degraded")"
	run mdadm --detail "$dev" || true

	# PV label + metadata area at the start, and the tail, for the end-of-run comparison.
	st=$DR_RUN/01-md$n-hashes.txt
	if [[ ! -e $st ]]; then
		local size
		size=$(blockdev --getsize64 "$dev")
		printf 'head %s\ntail %s\n' "$(hash_region "$dev" 0 $((1 << 20)))" \
			"$(hash_region "$dev" $((size - (1 << 20))) $((1 << 20)))" >"$st"
	fi
}

assemble 1
assemble 2

# Nothing may have reacted to the arrays appearing: this is the LVM autoactivation proof.
udevadm settle
dm=$(dmsetup info -c --noheadings -o name 2>/dev/null | grep -Ev '^No devices found|^pool[12]ov$|^drm-' || true)
if [[ ! -e $DR_RUN/01-activated ]]; then
	[[ -z $dm ]] && pass "no LV was autoactivated when the arrays appeared" ||
		die "something activated LVs on its own: $dm"
fi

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
	[[ $(blockdev --getro "$dev") == 1 ]] && pass "$vg/$lv active read-only ($dev)" || die "$dev is writable"
	dmsetup info "${dev#/dev/mapper/}" | grep 'READ-ONLY' >/dev/null && pass "dm table of $vg/$lv is read-only" ||
		die "dm table of $vg/$lv is not read-only"
	[[ $(dm_target "${dev#/dev/mapper/}") == linear ]] && pass "$vg/$lv is a plain linear mapping" ||
		warn "$vg/$lv mapping: $(dmsetup table "${dev#/dev/mapper/}")"
}

activate 1
activate 2
touch "$DR_RUN/01-activated"

lvs_active=$(dmsetup info -c --noheadings -o name | grep -Ev '^pool[12]ov$|^drm-' | sort | tr '\n' ' ')
want="$(lv_dev 1 | sed 's|/dev/mapper/||') $(lv_dev 2 | sed 's|/dev/mapper/||') "
[[ $lvs_active == "$want" ]] && pass "exactly the two LVs are active" || fail "active dm devices: $lvs_active (expected $want)"
for id in "${DR_MD1_MEMBERS[@]}" "${DR_MD2_MEMBERS[@]}"; do
	info "$(member_ov "$id"): md wrote $(dmsetup status "$(member_ov "$id")" | awk '{print $4}') sectors (used/total) into RAM"
done
assert_no_writes
