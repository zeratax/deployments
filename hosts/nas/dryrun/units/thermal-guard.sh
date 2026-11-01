#!/usr/bin/env bash
# Thermal guard of the dry-run image. Nobody knows what the fans do after kexec (UGOS's fan
# driver is gone, the EC most likely keeps the last duty), so every DR_THERMAL_INTERVAL
# seconds read every HDD (drivetemp hwmon, else smartctl), NVMe and the CPU package; if any
# HDD >= DR_HDD_MAX, NVMe >= DR_NVME_MAX or CPU >= DR_CPU_MAX °C in DR_THERMAL_SAMPLES
# consecutive samples, log it and reboot: UGOS takes the fans back.
# Writes the latest sample to DR_THERMAL_STATE ("<class> <device> <milli-°C>" per line).
set -euo pipefail
shopt -s nullglob
: "${DR_FACTS:=/etc/dryrun/facts.env}"
# shellcheck source=/dev/null
. "$DR_FACTS"

sample() {
	local h name dev b lbl t seen=" " d
	for h in "$DR_HWMON_ROOT"/hwmon*; do
		name=$(cat "$h/name" 2>/dev/null) || continue
		case $name in
		drivetemp)
			dev=${h##*/}
			for b in "$h"/device/block/*; do dev=${b##*/}; done
			t=$(cat "$h/temp1_input" 2>/dev/null) || continue
			printf 'hdd %s %s\n' "$dev" "$t"
			seen+="$dev "
			;;
		nvme)
			dev=${h##*/}
			[[ -e $h/device ]] && dev=$(basename "$(readlink -f "$h/device")")
			t=$(cat "$h/temp1_input" 2>/dev/null) || continue
			printf 'nvme %s %s\n' "$dev" "$t"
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
	# Rotating disks drivetemp does not cover (USB bridges): ask SMART, without spinning them up.
	for d in /sys/block/sd*; do
		dev=${d##*/}
		[[ $(cat "$d/queue/rotational" 2>/dev/null) == 1 && $seen != *" $dev "* ]] || continue
		[[ $(cat "$d/device/model" 2>/dev/null) == scsi_debug* ]] && continue
		t=$(smartctl -n standby -A -j "/dev/$dev" 2>/dev/null | jq -r '.temperature.current // empty' 2>/dev/null || true)
		[[ $t =~ ^[0-9]+$ ]] && printf 'hdd %s %s\n' "$dev" $((t * 1000))
	done
	return 0
}

streak=0 n=0 last_count=-1
while true; do
	readings=$(sample)
	hot=()
	count=0
	while read -r cls dev t; do
		[[ $t =~ ^-?[0-9]+$ ]] || continue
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

	{
		echo "# $(date '+%F %T') streak=$streak/$DR_THERMAL_SAMPLES limits hdd=${DR_HDD_MAX} nvme=${DR_NVME_MAX} cpu=${DR_CPU_MAX} °C"
		[[ -n $readings ]] && printf '%s\n' "$readings"
	} >"$DR_THERMAL_STATE.tmp"
	mv "$DR_THERMAL_STATE.tmp" "$DR_THERMAL_STATE"

	summary=$(awk '{ printf "%s:%s=%d ", $1, $2, $3 / 1000 }' <<<"$readings")
	if ((${#hot[@]} > 0)); then
		echo "thermal guard: HOT (sample $streak of $DR_THERMAL_SAMPLES): ${hot[*]}"
	elif ((count != last_count || n % DR_THERMAL_LOG_EVERY == 0)); then
		echo "thermal guard: $count sensors ok: $summary"
	fi
	last_count=$count
	n=$((n + 1))

	if ((streak >= DR_THERMAL_SAMPLES)); then
		echo "thermal guard: over the limit in $streak consecutive samples (${hot[*]}), rebooting into UGOS"
		wall "dry run: thermal guard tripped (${hot[*]}), rebooting into UGOS" 2>/dev/null || true
		systemctl --no-block reboot
		sleep infinity
	fi
	sleep "$DR_THERMAL_INTERVAL"
done
