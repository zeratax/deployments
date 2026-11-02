#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR disable=SC2015
# 06 hardware checks, all read-only: NIC, iGPU/VAAPI, disks + SMART, sensors, UPS, watchdog,
# the LED controller's I2C adapter (listed, never probed), and LAST the fans: load the
# frankcrawford it87 driver and only record fan/pwm values. Never writes a pwm file.
# Loading it87 is last on purpose: `ignore_resource_conflict` can race with ACPI and reset
# the box, and if that happens the log line right before it says why. For the same reason it
# is only loaded once 08 (the UGOS rollback image) has passed; DR_FORCE=1 overrides.
# (pass/warn/fail always return 0, so `cond && pass || fail` is a safe if/else: SC2015 off.)
# shellcheck source=lib.sh
. "${BASH_SOURCE[0]%/*}/lib.sh"
dr_init 06-hw-checks
require_pass 00-preflight
dr_guard
out=$DR_RUN/06-hw
mkdir -p "$out"

info "DMI: $(cat /sys/class/dmi/id/sys_vendor 2>/dev/null) $(cat /sys/class/dmi/id/product_name 2>/dev/null)," \
	"BIOS $(cat /sys/class/dmi/id/bios_version 2>/dev/null) ($(cat /sys/class/dmi/id/bios_date 2>/dev/null))"

# --- network --------------------------------------------------------------------------------
nic=$DR_NIC_NAME
ethtool "$nic" >"$out/ethtool-$nic.txt" 2>&1 || true
[[ $(cat "/sys/class/net/$nic/address" 2>/dev/null) == "$DR_NIC_MAC" ]] && pass "$nic is $DR_NIC_MAC" || fail "$nic is not $DR_NIC_MAC"
grep -q 'Link detected: yes' "$out/ethtool-$nic.txt" && pass "$nic link up, $(sed -n 's/^\s*Speed: //p' "$out/ethtool-$nic.txt")" ||
	fail "$nic has no link"
info "$nic driver: $(ethtool -i "$nic" 2>/dev/null | sed -n 's/^driver: //p'), addresses: $(ip -br addr show "$nic" | cut -c17-)"
info "all links: $(ip -br link | awk '{printf "%s %s %s; ", $1, $2, $3}')"
suffix=${DR_IPV6_TOKEN#static:}
ip -6 addr show dev "$nic" scope global | grep -F "$suffix/" >/dev/null && pass "IPv6 SLAAC address with token $suffix present" ||
	warn "no global IPv6 address ending in $suffix (RA not received yet, or Token= not applied)"
ip -6 addr show dev "$nic" | grep temporary >/dev/null && warn "$nic has a temporary (privacy) IPv6 address" || true

# --- iGPU -----------------------------------------------------------------------------------
lspci -nnk >"$out/lspci.txt" 2>&1 || true
grep -q '8086:4628' "$out/lspci.txt" && pass "iGPU 8086:4628 present" || fail "iGPU 8086:4628 not found"
if [[ -e /dev/dri/renderD128 ]]; then
	if LIBVA_DRIVER_NAME=iHD vainfo --display drm --device /dev/dri/renderD128 >"$out/vainfo.txt" 2>&1 &&
		grep -q 'iHD driver' "$out/vainfo.txt"; then
		pass "VAAPI via iHD works: $(grep -c 'VAProfile' "$out/vainfo.txt") profile/entrypoint pairs" \
			"(HEVC: $(grep -c 'VAProfileHEVC' "$out/vainfo.txt"), AV1: $(grep -c 'VAProfileAV1' "$out/vainfo.txt"))"
	else
		fail "vainfo with iHD failed (see $out/vainfo.txt)"
	fi
else
	fail "no /dev/dri/renderD128 (i915 not bound?)"
fi

# --- disks: presence, SMART (read-only queries), temperatures -------------------------------
for id in "${DR_DISKS[@]}" "${DR_DISKS_OPTIONAL[@]}"; do
	dev=$(byid "$id")
	if [[ ! -e $dev ]]; then
		warn "disk $id not present"
		continue
	fi
	smartctl -H -A -i "$dev" >"$out/smart-$id.txt" 2>&1 || true
	grep -Eq 'PASSED|SMART Health Status: OK' "$out/smart-$id.txt" && pass "SMART health OK: $id" ||
		warn "SMART health not confirmed for $id (see $out/smart-$id.txt)"
done
sensors >"$out/sensors.txt" 2>&1 || true
info "sensors: $(grep -cE '°C' "$out/sensors.txt") temperature readings (full output in $out/sensors.txt)"
[[ -r $DR_THERMAL_STATE ]] && sed 's/^/      /' "$DR_THERMAL_STATE" >&2

# --- UPS ------------------------------------------------------------------------------------
lsusb >"$out/lsusb.txt" 2>&1 || true
grep -qi "$DR_UPS_USB_ID" "$out/lsusb.txt" && pass "UPS $DR_UPS_USB_ID on USB: $(grep -i "$DR_UPS_USB_ID" "$out/lsusb.txt")" ||
	warn "UPS $DR_UPS_USB_ID not on USB"
nut-scanner -U -q >"$out/nut-scanner.txt" 2>&1 && grep -q usbhid-ups "$out/nut-scanner.txt" &&
	pass "nut-scanner finds a usbhid-ups device" || warn "nut-scanner did not find the UPS (see $out/nut-scanner.txt)"

# --- watchdog -------------------------------------------------------------------------------
for f in identity state timeout timeleft nowayout bootstatus; do
	printf '%s=%s ' "$f" "$(cat "/sys/class/watchdog/watchdog0/$f" 2>/dev/null || echo '?')"
done >"$out/watchdog.txt"
info "watchdog0: $(cat "$out/watchdog.txt")"
info "systemd: $(systemctl show -p WatchdogDevice -p RuntimeWatchdogUSec -p RebootWatchdogUSec -p WatchdogLastPingTimestamp | tr '\n' ' ')"

# --- power button: UGOS reads it through its own ug_gpio_btn driver; does NixOS see one? ----
names=(/sys/class/input/*/name)
pb=()
for f in "${names[@]}"; do
	if [[ $(cat "$f" 2>/dev/null) == "Power Button" ]]; then pb+=("${f%/name}"); fi
done
if ((${#pb[@]} > 0)); then
	pass "power button input present (${pb[*]}): a short press reboots into UGOS (logind HandlePowerKey=reboot)"
else
	warn "no 'Power Button' input: a short press does nothing here; use a long press (hard off), then press once to boot UGOS"
fi

# --- LEDs: list I2C adapters only (the HT32F52231 MCU sits at 0x3a on "SMBus I801 adapter") --
modprobe i2c-dev 2>/dev/null || true
i2cdetect -l >"$out/i2c-adapters.txt" 2>&1 || true
sed 's/^/      /' "$out/i2c-adapters.txt" >&2
grep -q 'SMBus I801 adapter' "$out/i2c-adapters.txt" && pass "SMBus I801 adapter present (LED MCU bus); no address probed" ||
	warn "no SMBus I801 adapter listed"

# --- fans, LAST: frankcrawford it87, record only ------------------------------------------
fan_record() {
	local h f
	for h in /sys/devices/platform/it87.*/hwmon/hwmon*; do
		echo "== $h ($(cat "$h/name"))"
		for f in "$h"/fan*_input "$h"/pwm[0-9] "$h"/pwm[0-9]_enable "$h"/pwm[0-9]_mode "$h"/temp*_input; do
			if [[ -r $f ]]; then printf '%s=%s\n' "${f##*/}" "$(cat "$f")"; fi
		done
	done
	return 0
}
it87_file=$(modinfo -n it87 2>/dev/null || true)
if [[ $it87_file == */updates/it87.ko* ]]; then
	pass "modprobe it87 resolves to the frankcrawford driver: $it87_file (version $(modinfo -F version it87 2>/dev/null))"
else
	fail "it87 resolves to '$it87_file', not the frankcrawford build in updates/; not loading it"
fi
load=1
if [[ $(cut -d' ' -f1 "$DR_RUN/08-image-system-disk.status" 2>/dev/null) != PASS ]]; then
	if [[ ${DR_FORCE:-0} == 1 ]]; then
		warn "08 (rollback image) has not passed; loading it87 anyway because DR_FORCE=1"
	else
		warn "it87 not loaded: it can reset the box, so run dryrun-08-image-system-disk first, then 06 again"
		load=0
	fi
fi
if ((load)) && [[ $it87_file == */updates/it87.ko* ]] && ! lsmod | grep '^it87 ' >/dev/null; then
	for opts in "" "ignore_resource_conflict=1"; do
		log ">>> loading it87 ${opts:-(no options)} NOW. If the box resets in the next minutes, this modprobe is why. <<<"
		kmsg "06: loading it87 ${opts:-without options}"
		sync
		sleep 2
		# shellcheck disable=SC2086 # $opts is zero or one word on purpose
		if modprobe it87 $opts 2>>"$out/it87-modprobe.txt"; then
			pass "it87 loaded ${opts:-without options}"
			break
		fi
		info "modprobe it87 ${opts:-without options} failed: $(tail -1 "$out/it87-modprobe.txt")"
	done
fi
sleep 2
fan_record >"$out/fans.txt"
if grep -q '^fan' "$out/fans.txt"; then
	# Expected on this board: pwm2/fan2 = CPU, pwm3/fan3 and pwm4/fan4 = drive bays, no pwm1/fan1.
	pass "fan readings recorded (read-only; pwm files untouched): $(grep -E '^(fan[0-9]_input|pwm[0-9](_enable)?)=' "$out/fans.txt" | tr '\n' ' ')"
else
	warn "no it87 fan readings (see $out/it87-modprobe.txt and dmesg)"
fi
dmesg | grep -i it87 | tail -5 | sed 's/^/      | /' >&2
assert_no_writes
