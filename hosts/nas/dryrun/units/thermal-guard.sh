#!/usr/bin/env bash
# Thermal guard of the dry-run image. Nobody knows what the fans do after kexec (UGOS's fan
# driver is gone, the EC most likely keeps the last duty), so every DR_THERMAL_INTERVAL
# seconds read every HDD (drivetemp hwmon, else smartctl), NVMe and the CPU package; if any
# HDD >= DR_HDD_MAX, NVMe >= DR_NVME_MAX or CPU >= DR_CPU_MAX °C in DR_THERMAL_SAMPLES
# consecutive samples, log it and reboot: UGOS takes the fans back.
# A sensor that goes silent is just as bad (an overheating disk can drop off the bus): every
# sensor ever seen is remembered (DR_THERMAL_SENSORS, kept across restarts of this unit); one
# that is missing gets a wall message at once and a reboot after DR_THERMAL_MISSING_SAMPLES
# consecutive misses. A disk in standby (smartctl) counts as present: it is not heating.
# Disks are keyed by their DR_DISKS by-id name, not the kernel's sdX/nvmeXnY (which changes
# when a disk re-enumerates), and every disk outside DR_DISKS is ignored in both the drivetemp
# and the smartctl branch: 00's scsi_debug self-test disk, a USB stick, the USB backup disk.
# Writes the latest sample to DR_THERMAL_STATE ("<class> <by-id> <milli-°C>|standby").
set -euo pipefail
shopt -s nullglob
: "${DR_FACTS:=/etc/dryrun/facts.env}"
# shellcheck source=/dev/null
. "$DR_FACTS"

trim() {
	local s=$1
	s=${s#"${s%%[![:space:]]*}"}
	printf '%s' "${s%"${s##*[![:space:]]}"}"
}
# Kernel name -> by-id, and NVMe controller serial -> by-id, for the disks of DR_DISKS only.
declare -A byid_of=() nvme_by_serial=()
map_disks() {
	local id dev s
	byid_of=() nvme_by_serial=()
	for id in "${DR_DISKS[@]}"; do
		dev=$(readlink -f "/dev/disk/by-id/$id" 2>/dev/null) || continue
		[[ -b $dev ]] || continue
		byid_of[${dev##*/}]=$id
		if [[ $id == nvme-* ]]; then
			s=$(udevadm info -q property -n "$dev" 2>/dev/null | sed -n 's/^ID_SERIAL_SHORT=//p')
			if [[ -n $s ]]; then nvme_by_serial[$(trim "$s")]=$id; fi
		fi
	done
}

sample() {
	local h name id b lbl t covered=" " out rc
	map_disks
	for h in "$DR_HWMON_ROOT"/hwmon*; do
		name=$(cat "$h/name" 2>/dev/null) || continue
		case $name in
		drivetemp)
			id=
			for b in "$h"/device/block/*; do id=${byid_of[${b##*/}]:-}; done
			[[ -n $id ]] || continue # not a DR_DISKS disk
			t=$(cat "$h/temp1_input" 2>/dev/null) || continue
			printf 'hdd %s %s\n' "$id" "$t"
			covered+="$id "
			;;
		nvme) # the hwmon hangs off the controller; its serial names the disk
			id=${nvme_by_serial[$(trim "$(cat "$h/device/serial" 2>/dev/null || true)")]:-}
			[[ -n $id ]] || continue
			t=$(cat "$h/temp1_input" 2>/dev/null) || continue
			printf 'nvme %s %s\n' "$id" "$t"
			;;
		coretemp)
			for lbl in "$h"/temp*_label; do
				if [[ $(cat "$lbl") == "Package id"* ]]; then
					t=$(cat "${lbl%_label}_input" 2>/dev/null) || continue
					printf 'cpu package %s\n' "$t"
				fi
			done
			;;
		esac
	done
	# DR_DISKS HDDs that drivetemp does not cover: ask SMART, without spinning them up.
	# "-n standby,3": exit 3 means the disk sleeps (smartctl(8) suggests 3 as the unique status).
	for id in "${DR_DISKS[@]}"; do
		[[ $id == ata-* && $covered != *" $id "* && -b /dev/disk/by-id/$id ]] || continue
		out=$(smartctl -n standby,3 -A -j "/dev/disk/by-id/$id" 2>/dev/null) && rc=0 || rc=$?
		if ((rc == 3)); then
			printf 'hdd %s standby\n' "$id"
			continue
		fi
		t=$(jq -r '.temperature.current // empty' <<<"$out" 2>/dev/null || true)
		[[ $t =~ ^[0-9]+$ ]] && printf 'hdd %s %s\n' "$id" $((t * 1000))
	done
	return 0
}

declare -A known=() misses=() now=()
if [[ -r $DR_THERMAL_SENSORS ]]; then
	while read -r key; do [[ -n $key ]] && known[$key]=1; done <"$DR_THERMAL_SENSORS"
	echo "thermal guard: (re)started, expecting ${#known[@]} sensors seen before: $(tr '\n' ',' <"$DR_THERMAL_SENSORS")"
fi

streak=0 n=0 last_count=-1
while true; do
	readings=$(sample)
	hot=() gone=() now=()
	count=0
	while read -r cls dev t; do
		[[ -n ${cls:-} ]] || continue
		key="$cls $dev"
		now[$key]=1
		if [[ -z ${known[$key]:-} ]]; then
			known[$key]=1
			printf '%s\n' "$key" >>"$DR_THERMAL_SENSORS"
			((n == 0)) || echo "thermal guard: new sensor $key"
		fi
		[[ $t =~ ^-?[0-9]+$ ]] || continue # standby
		count=$((count + 1))
		case $cls in
		hdd) max=$DR_HDD_MAX ;;
		nvme) max=$DR_NVME_MAX ;;
		cpu) max=$DR_CPU_MAX ;;
		*) continue ;;
		esac
		if ((t >= max * 1000)); then hot+=("$cls $dev $((t / 1000))°C >= ${max}°C"); fi
	done <<<"$readings"
	if ((${#hot[@]} > 0)); then streak=$((streak + 1)); else streak=0; fi

	for key in "${!known[@]}"; do
		if [[ -n ${now[$key]:-} ]]; then
			if ((${misses[$key]:-0} > 0)); then echo "thermal guard: sensor $key is back after ${misses[$key]} missed samples"; fi
			misses[$key]=0
			continue
		fi
		misses[$key]=$((${misses[$key]:-0} + 1))
		if ((${misses[$key]} == 1)); then
			echo "thermal guard: sensor $key MISSING; reboot after $DR_THERMAL_MISSING_SAMPLES samples without it"
			wall "dry run: thermal guard lost sensor $key; rebooting into UGOS unless it is back within $DR_THERMAL_MISSING_SAMPLES samples" 2>/dev/null || true
		fi
		if ((${misses[$key]} >= DR_THERMAL_MISSING_SAMPLES)); then gone+=("$key"); fi
	done

	{
		echo "# $(date '+%F %T') streak=$streak/$DR_THERMAL_SAMPLES limits hdd=${DR_HDD_MAX} nvme=${DR_NVME_MAX} cpu=${DR_CPU_MAX} °C"
		for key in "${!misses[@]}"; do
			if ((${misses[$key]} > 0)); then echo "# MISSING $key for ${misses[$key]}/$DR_THERMAL_MISSING_SAMPLES samples"; fi
		done
		[[ -n $readings ]] && printf '%s\n' "$readings"
	} >"$DR_THERMAL_STATE.tmp"
	mv "$DR_THERMAL_STATE.tmp" "$DR_THERMAL_STATE"

	summary=$(awk '{ printf "%s:%s=%s ", $1, $2, ($3 ~ /^-?[0-9]+$/ ? int($3 / 1000) : $3) }' <<<"$readings")
	if ((${#hot[@]} > 0)); then
		echo "thermal guard: HOT (sample $streak of $DR_THERMAL_SAMPLES): ${hot[*]}"
	elif ((count != last_count || n % DR_THERMAL_LOG_EVERY == 0)); then
		echo "thermal guard: $count sensors ok: $summary"
	fi
	last_count=$count
	n=$((n + 1))

	why=
	if ((streak >= DR_THERMAL_SAMPLES)); then
		why="over the limit in $streak consecutive samples (${hot[*]})"
	elif ((${#gone[@]} > 0)); then
		why="sensor missing for $DR_THERMAL_MISSING_SAMPLES consecutive samples (${gone[*]})"
	fi
	if [[ -n $why ]]; then
		echo "thermal guard: $why, rebooting into UGOS"
		wall "dry run: thermal guard tripped: $why; rebooting into UGOS" 2>/dev/null || true
		systemctl --no-block reboot
		sleep infinity
	fi
	sleep "$DR_THERMAL_INTERVAL"
done
