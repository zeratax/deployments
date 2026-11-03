#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# installer-wait <step> [timeout seconds, default 540]: block until the detached step (installer-run)
# has ended, then print its summary with the RESULT line. Exit 0 on PASS, 1 on FAIL, 2 while it
# is still running at the timeout (call it again), 3 if the step has no result at all. The default
# stays under the ~10 minutes an agent's foreground command gets.
set -euo pipefail
: "${DR_FACTS:=/etc/installer/facts.env}"
# shellcheck source=/dev/null
. "$DR_FACTS"
lx=${BASH_SOURCE[0]%/*}
# shellcheck source=step-name.sh
. "$lx/step-name.sh"

(($# >= 1)) || {
	echo "usage: installer-wait <step> [timeout seconds]" >&2
	exit 2
}
step=$(step_name "$1") || {
	echo "installer-wait: no step '$1'" >&2
	exit 3
}
timeout=${2:-540}
[[ $timeout =~ ^[0-9]+$ ]] || {
	echo "installer-wait: the timeout is in seconds" >&2
	exit 2
}
unit=installer-$step
end=$((SECONDS + timeout))
while :; do
	state=$(systemctl show -p ActiveState --value "$unit" 2>/dev/null || echo inactive)
	case $state in
	active | activating | deactivating | reloading) ;;
	*) break ;;
	esac
	if ((SECONDS >= end)); then
		echo "installer-wait: $unit is still running after ${timeout}s (installer-wait $step again; installer-status)" >&2
		exit 2
	fi
	sleep 2
done
st=$DR_RUN/$step.status
log=$DR_RUN/$step.log
if [[ ! -r $st ]]; then
	echo "installer-wait: $step has no result (never started, or killed before its summary): tail $log" >&2
	exit 3
fi
# This run's summary: the last one in the log.
if [[ -r $log ]]; then
	awk '/^----- .* summary -----$/ { buf = "" } { buf = buf $0 "\n" } END { printf "%s", buf }' "$log" | grep -v '^$' || true
fi
read -r result _ <"$st"
[[ $result == PASS ]]
