#!/usr/bin/env bash
# The installer's read-only rule, run by udev for every add/change event of an sd*/nvme* disk
# or partition, and the allowlist lookup the procedure uses:
#   ro-helper udev <devnode>     BLKROSET, unless the write allowlist covers the device
#   ro-helper covered <name>     exit 0 if the allowlist covers kernel device <name>
# The allowlist ($DR_RW_ALLOW, lines "<disk|part> <kernel name> <diskseq> ...") is written by
# rw_allow (lib-installer.sh) BEFORE the device is made writable, so no later event can undo a
# step's deliberate flip, and every device that is not on it is set read-only again on every
# event (udev synthesizes "change" events, e.g. when a writer closes a device). A "part" entry
# also covers its disk (the kernel ORs the disk's read-only flag into its partitions), never
# the disk's other partitions. An entry only covers the device with that diskseq: a disk that
# re-enumerates is a new device, read-only again.
set -euo pipefail
allow=${DR_RW_ALLOW:-/run/installer/rw-allow}

covered() {
	local name=$1 disk=$1 seq kind kname kseq _
	[[ -r $allow ]] || return 1
	if [[ -e /sys/class/block/$name/partition ]]; then
		disk=$(basename "$(readlink -f "/sys/class/block/$name/..")")
	fi
	seq=$(cat "/sys/class/block/$disk/diskseq" 2>/dev/null || echo 0)
	while read -r kind kname kseq _; do
		[[ $kseq == "$seq" ]] || continue
		case $kind in
		disk) [[ $kname == "$disk" ]] && return 0 ;; # the disk and its partitions
		part)
			[[ $kname == "$name" ]] && return 0 # the partition itself
			# ... and its disk
			if [[ $name == "$disk" && -e /sys/class/block/$kname/partition ]] &&
				[[ $(basename "$(readlink -f "/sys/class/block/$kname/..")") == "$disk" ]]; then
				return 0
			fi
			;;
		esac
	done <"$allow"
	return 1
}

case ${1:-} in
udev)
	dev=${2:?devnode}
	covered "${dev##*/}" && exit 0
	exec blockdev --setro "$dev"
	;;
covered) covered "${2:?kernel name}" ;;
*)
	echo "usage: $0 udev <devnode> | covered <name>" >&2
	exit 2
	;;
esac
