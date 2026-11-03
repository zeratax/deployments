#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# installer-run <step> [args...]: run a step as the transient unit installer-<step>, detached from
# the ssh session, and follow its log until it ends. A dropped session, Ctrl-C or a timeout of the
# calling command only ends the following; the step runs on, `installer-wait <step>` picks it up.
# Exits like installer-wait: 0 only on PASS.
#   <step>  02 .. 06 (or the full name, 04-prepare-pools), or rollback
# Not for 01 `stream` and `rollback --restore-system-disk`: their data comes through the session's
# pipe, so they run in the session (installer-01-image-system-disk ..., installer-rollback-to-ugos
# ...), and a dropped session ends them (RUNBOOK). Steps that ask (02, 03) need --yes here.
set -euo pipefail
: "${DR_FACTS:=/etc/installer/facts.env}"
# shellcheck source=/dev/null
. "$DR_FACTS"
lx=${BASH_SOURCE[0]%/*}
# shellcheck source=step-name.sh
. "$lx/step-name.sh"

(($# >= 1)) || {
	echo "usage: installer-run <step> [args...]" >&2
	exit 2
}
step=$(step_name "$1") || {
	echo "installer-run: no step '$1' (02 .. 06, rollback)" >&2
	exit 2
}
shift
case $step in
0[2-6]-* | rollback-to-ugos) ;;
*)
	echo "installer-run: $step runs in the session (01 streams through it; 00 is quick): installer-$step" >&2
	exit 2
	;;
esac
for a in "$@"; do
	if [[ $a == --restore-system-disk ]]; then
		echo "installer-run: the image comes through the session's stdin: run installer-rollback-to-ugos in the session" >&2
		exit 2
	fi
done
unit=installer-$step
if systemctl is-active -q "$unit"; then
	echo "installer-run: $unit is running already; follow it with installer-wait $step" >&2
	exit 2
fi
systemctl reset-failed "$unit" 2>/dev/null || true
cmd=$(command -v "installer-$step") || {
	echo "installer-run: installer-$step not found" >&2
	exit 2
}
log=$DR_RUN/$step.log
from=$(($(stat -c %s "$log" 2>/dev/null || echo 0) + 1))
rm -f "$DR_RUN/$step.status" # installer-wait reads this run's result, not an older one
env=()
for v in DR_FORCE DR_YES; do
	if [[ -n ${!v:-} ]]; then env+=("--setenv=$v=${!v}"); fi
done
systemd-run --unit="$unit" --collect --quiet --description="NAS installer step $step" "${env[@]}" -- "$cmd" "$@"
echo "== $unit started (detached; installer-wait $step to come back to it)" >&2
pid=0
for _ in $(seq 50); do
	pid=$(systemctl show -p MainPID --value "$unit" 2>/dev/null || echo 0)
	[[ $pid != 0 ]] && break
	systemctl is-active -q "$unit" || break
	sleep 0.1
done
for _ in $(seq 50); do
	[[ -e $log ]] && break
	sleep 0.1
done
if [[ $pid != 0 && -e $log ]]; then
	tail -c +"$from" --pid="$pid" -F "$log" 2>/dev/null || true
fi
exec installer-wait "$step" "${INSTALLER_WAIT:-86400}"
