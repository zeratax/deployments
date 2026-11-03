# shellcheck shell=bash
# step_name <name>: the full step name for "02", "02-assemble", "rollback" ... (installer-run,
# installer-wait); the steps are the scripts next to this file.
step_name() {
	local s=$1 f
	case $s in
	rollback | rollback-to-ugos)
		echo rollback-to-ugos
		return 0
		;;
	esac
	for f in "${BASH_SOURCE[0]%/*}"/[0-9][0-9]-*.sh; do
		f=${f##*/}
		f=${f%.sh}
		if [[ $f == "$s" || $f == "$s"-* ]]; then
			echo "$f"
			return 0
		fi
	done
	return 1
}
