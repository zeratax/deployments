#!/usr/bin/env bash
# Dead-man switches of the kexec images (dry run, installer), run by their timers. A plain
# `systemctl reboot` returns the box to UGOS (the firmware boots UGOS from its own NVMe).
#   alive:  OnBootSec=<alive timeout>; reboot unless /run/<name>-alive exists. Covers "booted
#           but nobody could log in", e.g. the network never came up.
#   cap:    OnBootSec=<max runtime>, re-run every <recheck>; reboot unless /run/<name>-extend
#           was touched less than DR_EXTEND_VALID seconds (2 h) ago, after a wall warning and
#           DR_CAP_GRACE seconds to touch it. An operator who vanishes holds the box for 2 h
#           after the last touch at most; re-touch it to renew.
#   extend: run by a path unit whenever /run/<name>-extend changes; logs the renewal.
# Held (a file in DR_HOLD_DIR, the installer only): neither switch reboots, it logs why. Once
# the installer has changed the pools, a reboot would boot UGOS on them, which is not a known
# state; the way back is the installer's rollback.
set -euo pipefail
shopt -s nullglob
# shellcheck source=/dev/null
. "${DR_FACTS:-/etc/dryrun/facts.env}" 2>/dev/null || true
name=${DR_NAME:-dryrun}
title=${DR_TITLE:-dry run}
extend=/run/$name-extend
alive=/run/$name-alive
valid=${DR_EXTEND_VALID:-7200}

# Prints the hold reasons and succeeds while the image is held.
held() {
	local f reasons=()
	[[ -n ${DR_HOLD_DIR:-} ]] || return 1
	for f in "$DR_HOLD_DIR"/*; do reasons+=("${f##*/}: $(head -c 300 "$f" | tr '\n' ' ')"); done
	((${#reasons[@]} > 0)) || return 1
	printf '%s\n' "${reasons[@]}"
}

reboot_now() {
	local why
	if why=$(held); then
		echo "$1; NOT rebooting, held by: $why"
		wall "$title: $1, but held (no reboot): $why" 2>/dev/null || true
		return 0
	fi
	echo "$1"
	wall "$title: $1" 2>/dev/null || true
	systemctl --no-block reboot
}
# Seconds since /run/<name>-extend was last touched; fails if it does not exist.
extend_age() {
	local m
	m=$(stat -c %Y "$extend" 2>/dev/null) || return 1
	echo $(($(date +%s) - m))
}
until_str() { date -d "@$(($(stat -c %Y "$extend") + valid))" '+%F %T'; }

case ${1:-} in
alive)
	if [[ -e $alive ]]; then
		echo "dead-man(alive): $alive present, staying up"
	else
		reboot_now "dead-man(alive): no $alive $(cut -d. -f1 /proc/uptime)s after boot, rebooting into UGOS"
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
	if why=$(held); then
		echo "dead-man(cap): maximum runtime reached, but held (no reboot): $why"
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
	wall "$title: $msg" 2>/dev/null || true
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
