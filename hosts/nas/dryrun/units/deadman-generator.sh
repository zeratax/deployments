#!/usr/bin/env bash
# systemd generator: lets the kernel command line override the dead-man intervals, e.g.
#   dryrun.alive=30min dryrun.cap=6h dryrun.cap_recheck=10min dryrun.cap_grace=120
# (the prefix is the image's DR_NAME: dryrun, installer). The launcher's --alive/--cap pass
# these; the VM tests use them to shorten the timers. Values must look like systemd time
# spans; anything else is ignored.
#
# An empty On*Sec= resets ALL triggers of a timer (systemd.timer(5)), so each timer gets one
# drop-in with its complete trigger list, defaults from the image config (facts.env).
set -euo pipefail
out=${1:?generator output directory}
span='^[0-9]+(us|ms|s|sec|m|min|h|d)?$'

# shellcheck source=/dev/null
. "${DR_FACTS:-/etc/dryrun/facts.env}" 2>/dev/null || true
name=${DR_NAME:-dryrun}
alive=${DR_DEADMAN_ALIVE:-20min} cap=${DR_DEADMAN_CAP:-4h} recheck=${DR_DEADMAN_RECHECK:-15min}
grace='' set_alive=0 set_cap=0

dropin() { # <unit> <section> <lines...>
	local unit=$1 section=$2
	shift 2
	mkdir -p "$out/$unit.d"
	{
		printf '[%s]\n' "$section"
		printf '%s\n' "$@"
	} >"$out/$unit.d/50-cmdline.conf"
}

read -r -a args </proc/cmdline
for a in "${args[@]}"; do
	[[ $a == "$name".*=* ]] || continue
	key=${a%%=*} val=${a#*=}
	if [[ ! $val =~ $span ]]; then
		echo "$name deadman generator: ignoring malformed $a" 2>/dev/null >/dev/kmsg || true
		continue
	fi
	case ${key#"$name".} in
	alive) alive=$val set_alive=1 ;;
	cap) cap=$val set_cap=1 ;;
	cap_recheck) recheck=$val set_cap=1 ;;
	cap_grace) if [[ $val =~ ^[0-9]+$ ]]; then grace=$val; fi ;;
	esac
done

if ((set_alive)); then dropin "$name-deadman-alive.timer" Timer OnBootSec= "OnBootSec=$alive"; fi
if ((set_cap)); then dropin "$name-deadman-cap.timer" Timer OnBootSec= "OnBootSec=$cap" "OnUnitActiveSec=$recheck"; fi
if [[ -n $grace ]]; then dropin "$name-deadman-cap.service" Service "Environment=DR_CAP_GRACE=$grace"; fi
exit 0
