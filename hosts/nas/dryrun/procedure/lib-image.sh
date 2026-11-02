# shellcheck shell=bash disable=SC2015
# Imaging of the UGOS system NVMe, shared by the dry run (08-image-system-disk.sh) and the
# installer (01-image-system-disk.sh). Source lib.sh (or the installer's lib) first, then:
#   image_system_disk_main <step> <prerequisite step> "$@"
#
# Read-only: dd -> zstd -T0 -3 -> age (to Jona's key; --plain skips it) -> stdout or ssh. The
# sha256 of the raw, compressed and encrypted streams is taken here on the NAS, on the way (tee
# into sha256sum). Then the quiescent source is read a second time and must hash the same, and
# its GPT and filesystems are checked read-only (sgdisk -v, e2fsck -fn, fsck.vfat -n, each on a
# dm-snapshot of the partition). The image is byte-identical to the source, so those results
# hold for the image too. There is no public UGOS recovery image: this one is the rollback, and
# verify-image.sh re-checks the stored copy on the receiving host. The image holds secrets
# (UGOS's SSH host keys, smbpasswd, the nasdb key and OTP secret), hence the encryption: only
# Jona's age identity can read it.
#
# Usage of the step:
#   <step> stream [--recipient AGE1...] [--plain]
#       writes the image to stdout; pull it from the receiving host (the default, RUNBOOK):
#       (umask 077; ssh root@<nas> <step> stream > ugos-system-....img.zst.age)
#   <step> push <user@host> <remote-dir> [--recipient AGE1...] [--plain]
#       streams to the target over ssh. That needs your agent forwarded (ssh -A) into a box
#       whose host key nobody can verify, so only when pulling is impossible.
# Hashes: $DR_RUN/<step number>-system-disk.sha256, lines "<sha256>  raw|zst|age|reread".
image_system_disk_main() {
	local step=$1 prereq=$2
	shift 2
	usage() {
		echo "usage: $DR_NAME-$step stream|push <user@host> <remote-dir> [--recipient AGE1...] [--plain]" >&2
		exit 2
	}
	local mode=${1:-} target='' rdir='' recipient=$DR_AGE_RECIPIENT plain=0
	case $mode in
	stream) shift ;;
	push)
		(($# >= 3)) || usage
		target=$2 rdir=$3
		shift 3
		;;
	*) usage ;;
	esac
	while (($#)); do
		case $1 in
		--recipient)
			[[ ${2:-} == age1* ]] || usage
			recipient=$2
			shift
			;;
		--plain) plain=1 ;;
		*) usage ;;
		esac
		shift
	done

	if [[ $mode == stream ]]; then dr_init "$step" stream; else dr_init "$step"; fi
	require_pass "$prereq"
	dr_guard

	disk=$(byid "$DR_SYSTEM_DISK")
	[[ -b $disk ]] || die "system disk $DR_SYSTEM_DISK not found"
	# An image may refuse a disk that is not the one it should take (the installer: one that
	# holds NixOS already, which would overwrite the UGOS image with a useless one).
	if declare -F image_precheck >/dev/null; then image_precheck "$disk"; fi
	[[ $(blockdev --getro "$disk") == 1 ]] || die "$disk is writable"
	size=$(blockdev --getsize64 "$disk")
	name=ugos-system-$DR_SYSTEM_DISK-$(date +%Y%m%d)
	labels=(raw zst age) ext=img.zst.age
	if ((plain)); then labels=(raw zst) ext=img.zst; fi
	info "imaging $disk -> $(readlink -f "$disk"), $((size >> 20)) MiB, as $name.$ext" \
		"$( ((plain)) && echo "(NOT encrypted: store it 0600)" || echo "(encrypted to $recipient)")"

	num=${step%%-*}
	work=$DR_RUN/$num
	rm -rf "$work"
	mkdir -p "$work"
	pids=()
	for l in "${labels[@]}"; do
		mkfifo "$work/$l"
		sha256sum <"$work/$l" | cut -d' ' -f1 >"$work/$l.sha256" &
		pids+=("$!")
	done

	image() {
		if ((plain)); then
			dd if="$disk" bs=4M iflag=direct status=none | pv -f -s "$size" -i 10 -N "$DR_SYSTEM_DISK" |
				tee "$work/raw" | zstd -T0 -3 -q -c | tee "$work/zst"
		else
			dd if="$disk" bs=4M iflag=direct status=none | pv -f -s "$size" -i 10 -N "$DR_SYSTEM_DISK" |
				tee "$work/raw" | zstd -T0 -3 -q -c | tee "$work/zst" | age -r "$recipient" | tee "$work/age"
		fi
	}
	start=$(date +%s)
	rc=0
	case $mode in
	stream) image || rc=$? ;;
	push)
		ssh_opts=(-o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ServerAliveInterval=30)
		# Remote commands are built here on purpose; %q keeps the paths intact on the far side.
		qdir=$(printf '%q' "$rdir") qimg=$(printf '%q' "$rdir/$name.$ext")
		# shellcheck disable=SC2029
		run ssh "${ssh_opts[@]}" "$target" "umask 077 && mkdir -p $qdir" || die "cannot reach $target (did you connect with ssh -A?)"
		# shellcheck disable=SC2029
		image | ssh "${ssh_opts[@]}" "$target" "umask 077 && cat > $qimg.part" || rc=$?
		;;
	esac
	wait "${pids[@]}"
	# The image is complete: nothing printed from here on may land in the receiver's file.
	exec 1>&2
	((rc == 0)) || die "imaging pipeline failed (exit $rc)"
	info "streamed in $(($(date +%s) - start))s"
	hashes=$DR_RUN/$num-system-disk.sha256
	for l in "${labels[@]}"; do printf '%s  %s\n' "$(cat "$work/$l.sha256")" "$l"; done >"$hashes"

	# The image is only a rollback if it is the disk: read the quiescent source again.
	blockdev --flushbufs "$disk"
	reread=$(dd if="$disk" bs=4M iflag=direct status=none | sha256sum | cut -d' ' -f1)
	printf '%s  reread\n' "$reread" >>"$hashes"
	[[ $reread == "$(cat "$work/raw.sha256")" ]] && pass "second read of the source hashes like the raw stream" ||
		fail "the source read differently the second time: the image is not a rollback"

	# GPT and filesystems of the byte-identical source, all read-only. An ext4 journal that was
	# not replayed, or a FAT dirty bit, means "not unmounted cleanly": noted, not a failure.
	# The fscks run on a dm-snapshot of each partition: even `e2fsck -n` fsyncs the device as it
	# closes it, and that cache flush passes the read-only flag (the block layer lets empty
	# flushes through) and counts as a write. A snapshot sends flushes to its RAM COW instead.
	fsck_log=$DR_RUN/$num-source-fsck.txt
	{ sgdisk -v "$disk" 2>&1 || true; } >"$fsck_log"
	grep -q 'No problems found' "$fsck_log" && pass "sgdisk -v: the GPT of $disk is consistent" ||
		fail "sgdisk -v reports GPT problems (see $fsck_log)"
	for p in "/sys/class/block/$(basename "$(readlink -f "$disk")")"/*/partition; do
		part=/dev/$(basename "${p%/partition}")
		type=$(blkid -p -o value -s TYPE "$part" 2>/dev/null || true)
		case $type in
		ext2 | ext3 | ext4) tool=(e2fsck -fn) ;;
		vfat) tool=(fsck.vfat -n) ;;
		*)
			info "$part: ${type:-no filesystem}, nothing to check"
			continue
			;;
		esac
		ov=drm-sys-${part##*/}
		make_snapshot "$ov" "$part" "$DR_COW_MEMBER"
		[[ $(dm_target "$ov") == snapshot ]] || die "$ov is not a snapshot"
		echo "== ${tool[*]} $part (via /dev/mapper/$ov)" >>"$fsck_log"
		out=$("${tool[@]}" "/dev/mapper/$ov" 2>&1) && prc=0 || prc=$?
		printf '%s\n' "$out" >>"$fsck_log"
		remove_snapshot "$ov"
		if ((prc == 0)); then
			pass "${tool[*]} $part: clean"
		elif grep -Eq 'skipping journal recovery|Dirty bit is set' <<<"$out"; then
			warn "${tool[*]} $part exited $prc: not unmounted cleanly, so inconclusive (see $fsck_log)"
		else
			fail "${tool[*]} $part exited $prc (see $fsck_log)"
		fi
	done

	if [[ $mode == push ]]; then
		# shellcheck disable=SC2029
		ssh "${ssh_opts[@]}" "$target" "mv $qimg.part $qimg && cat > $(printf '%q' "$rdir/$name.sha256")" <"$hashes" ||
			die "could not finalize the image on $target"
		pass "image and hashes written to $target:$rdir/$name.$ext"
	fi
	info "hashes, computed here on the NAS ($hashes):"
	sed 's/^/      /' "$hashes" >&2
	info "on the receiving host, before relying on the image (the RUNBOOK gate before any wipe):"
	info "  ssh ... root@${DR_ADDRESS%/*} cat $hashes > $name.sha256"
	info "  hosts/nas/dryrun/verify-image.sh --hashes $name.sha256 $name.$ext"
	assert_no_writes
}
