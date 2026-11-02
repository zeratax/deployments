#!/usr/bin/env bash
# Dead-man switches of the dry-run image, run by its timers. A plain `systemctl reboot`
# returns the box to UGOS (the firmware boots UGOS from its own NVMe).
#   alive:  OnBootSec=<alive timeout>; reboot unless /run/dryrun-alive exists. Covers "booted
#           but nobody could log in", e.g. the network never came up.
#   cap:    OnBootSec=<max runtime>, re-run every <recheck>; reboot unless /run/dryrun-extend
#           was touched less than DR_EXTEND_VALID seconds (2 h) ago, after a wall warning and
#           DR_CAP_GRACE seconds to touch it. An operator who vanishes holds the box for 2 h
#           after the last touch at most; re-touch it to renew.
#   extend: run by a path unit whenever /run/dryrun-extend changes; logs the renewal.
set -euo pipefail
extend=/run/dryrun-extend
valid=${DR_EXTEND_VALID:-7200}

reboot_now() {
	echo "$1"
	wall "dry run: $1" 2>/dev/null || true
	systemctl --no-block reboot
}
# Seconds since /run/dryrun-extend was last touched; fails if it does not exist.
extend_age() {
	local m
	m=$(stat -c %Y "$extend" 2>/dev/null) || return 1
	echo $(($(date +%s) - m))
}
until_str() { date -d "@$(($(stat -c %Y "$extend") + valid))" '+%F %T'; }

case ${1:-} in
alive)
	if [[ -e /run/dryrun-alive ]]; then
		echo "dead-man(alive): /run/dryrun-alive present, staying up"
	else
		reboot_now "dead-man(alive): no /run/dryrun-alive $(cut -d. -f1 /proc/uptime)s after boot, rebooting into UGOS"
	fi
	;;
extend)
	if age=$(extend_age); then
		echo "dead-man(extend): $extend touched ${age}s ago: the cap holds until $(until_str), touch it again to renew"
	else
		echo "dead-man(extend): $extend removed: the cap reboots at its next check"
	fi
	;;
cap)
	if age=$(extend_age) && ((age < valid)); then
		echo "dead-man(cap): $extend is ${age}s old (valid ${valid}s), staying up until $(until_str) unless renewed"
		exit 0
	fi
	if [[ -e $extend ]]; then
		why="$extend expired ($(extend_age)s old, valid ${valid}s)"
	else
		why="no $extend"
	fi
	grace=${DR_CAP_GRACE:-60}
	msg="dead-man(cap): maximum runtime reached and $why, rebooting into UGOS in ${grace}s unless $extend is touched"
	echo "$msg"
	wall "dry run: $msg" 2>/dev/null || true
	sleep "$grace"
	if age=$(extend_age) && ((age < valid)); then
		echo "dead-man(cap): renewed at the last moment, staying up"
	else
		reboot_now "dead-man(cap): maximum runtime reached, rebooting into UGOS"
	fi
	;;
*)
	echo "usage: $0 alive|cap|extend" >&2
	exit 2
	;;
esac
