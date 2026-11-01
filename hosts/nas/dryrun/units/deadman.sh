#!/usr/bin/env bash
# Dead-man switches of the dry-run image, run by its timers. A plain `systemctl reboot`
# returns the box to UGOS (the firmware boots UGOS from its own NVMe).
#   alive: OnBootSec=<alive timeout>; reboot unless /run/dryrun-alive exists. Covers "booted
#          but nobody could log in", e.g. the network never came up.
#   cap:   OnBootSec=<max runtime>, re-armed every <recheck>; reboot unless /run/dryrun-extend
#          exists, after a wall warning and DR_CAP_GRACE seconds to create it.
set -euo pipefail

reboot_now() {
	echo "$1"
	wall "dry run: $1" 2>/dev/null || true
	systemctl --no-block reboot
}

case ${1:-} in
alive)
	if [[ -e /run/dryrun-alive ]]; then
		echo "dead-man(alive): /run/dryrun-alive present, staying up"
	else
		reboot_now "dead-man(alive): no /run/dryrun-alive $(cut -d. -f1 /proc/uptime)s after boot, rebooting into UGOS"
	fi
	;;
cap)
	if [[ -e /run/dryrun-extend ]]; then
		echo "dead-man(cap): /run/dryrun-extend present, staying up (checked again later)"
		exit 0
	fi
	grace=${DR_CAP_GRACE:-60}
	msg="dead-man(cap): maximum runtime reached, rebooting into UGOS in ${grace}s unless /run/dryrun-extend is created"
	echo "$msg"
	wall "dry run: $msg" 2>/dev/null || true
	sleep "$grace"
	if [[ -e /run/dryrun-extend ]]; then
		echo "dead-man(cap): extended at the last moment, staying up"
	else
		reboot_now "dead-man(cap): maximum runtime reached, rebooting into UGOS"
	fi
	;;
*)
	echo "usage: $0 alive|cap" >&2
	exit 2
	;;
esac
