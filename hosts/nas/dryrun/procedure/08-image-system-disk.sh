#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR disable=SC2015
# 08 image the UGOS system NVMe (read-only) as the UGOS rollback: dd -> zstd -T0 -> target,
# hashing the raw stream and the compressed stream on the way (tee into sha256sum).
# There is no public UGOS recovery image, so this image is the rollback for phase 4.
#
# Usage:
#   dryrun-08-image-system-disk push <user@host> <remote-dir>
#       streams to the target over ssh. The image has no private keys: connect to the NAS
#       with `ssh -A` so this ssh can use your forwarded agent.
#   dryrun-08-image-system-disk stream
#       writes the zstd stream to stdout, for pulling from a host that the NAS cannot reach:
#       ssh root@<nas> dryrun-08-image-system-disk stream > ugos-system.img.zst
#   Both modes leave the hashes in /run/dryrun/08-system-disk.{raw,zst}.sha256.
# (pass/warn/fail always return 0, so `cond && pass || fail` is a safe if/else: SC2015 off.)
# shellcheck source=lib.sh
. "${BASH_SOURCE[0]%/*}/lib.sh"
mode=${1:-}
case $mode in
push) (($# == 3)) || {
	echo "usage: $0 push <user@host> <remote-dir>" >&2
	exit 2
} ;;
stream) ;;
*)
	echo "usage: $0 push <user@host> <remote-dir> | stream" >&2
	exit 2
	;;
esac
if [[ $mode == stream ]]; then dr_init 08-image-system-disk stream; else dr_init 08-image-system-disk; fi
dr_guard

disk=$(byid "$DR_SYSTEM_DISK")
[[ -b $disk ]] || die "system disk $DR_SYSTEM_DISK not found"
[[ $(blockdev --getro "$disk") == 1 ]] || die "$disk is writable"
size=$(blockdev --getsize64 "$disk")
name=ugos-system-$DR_SYSTEM_DISK-$(date +%Y%m%d)
info "imaging $disk -> $(readlink -f "$disk"), $((size >> 20)) MiB, as $name.img.zst"

work=$DR_RUN/08
rm -rf "$work"
mkdir -p "$work"
mkfifo "$work/raw" "$work/zst"
sha256sum <"$work/raw" | sed "s|-\$|$name.img|" >"$work/raw.sha256" &
raw_pid=$!
sha256sum <"$work/zst" | sed "s|-\$|$name.img.zst|" >"$work/zst.sha256" &
zst_pid=$!

image() {
	dd if="$disk" bs=4M iflag=direct status=none |
		pv -f -s "$size" -i 10 -N "$DR_SYSTEM_DISK" |
		tee "$work/raw" |
		zstd -T0 -3 -q -c |
		tee "$work/zst"
}
start=$(date +%s)
rc=0
case $mode in
stream) image || rc=$? ;;
push)
	target=$2
	ssh_opts=(-o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ServerAliveInterval=30)
	# Remote commands are built here on purpose; %q keeps the paths intact on the far side.
	rdir=$(printf '%q' "$3") rimg=$(printf '%q' "$3/$name.img")
	# shellcheck disable=SC2029
	run ssh "${ssh_opts[@]}" "$target" "mkdir -p $rdir" || die "cannot reach $target (did you connect with ssh -A?)"
	# shellcheck disable=SC2029
	image | ssh "${ssh_opts[@]}" "$target" "cat > $rimg.zst.part" || rc=$?
	;;
esac
wait "$raw_pid" "$zst_pid"
cp "$work/raw.sha256" "$DR_RUN/08-system-disk.raw.sha256"
cp "$work/zst.sha256" "$DR_RUN/08-system-disk.zst.sha256"
((rc == 0)) || die "imaging pipeline failed (exit $rc)"
info "done in $(($(date +%s) - start))s"
pass "raw sha256:  $(cat "$DR_RUN/08-system-disk.raw.sha256")"
pass "zstd sha256: $(cat "$DR_RUN/08-system-disk.zst.sha256")"

if [[ $mode == push ]]; then
	# shellcheck disable=SC2029
	ssh "${ssh_opts[@]}" "$target" "mv $rimg.zst.part $rimg.zst && cat > $rimg.sha256" \
		<"$DR_RUN/08-system-disk.raw.sha256" || die "could not finalize the image on $target"
	# shellcheck disable=SC2029
	ssh "${ssh_opts[@]}" "$target" "cat > $rimg.zst.sha256" <"$DR_RUN/08-system-disk.zst.sha256"
	pass "image and hashes written to $target:$3/$name.img.zst"
fi
info "verify on the receiving host before relying on it (RUNBOOK step 08):"
info "  zstd -t $name.img.zst && sha256sum -c $name.img.zst.sha256"
info "  zstd -dc $name.img.zst | sha256sum   # must equal $(cut -d' ' -f1 "$DR_RUN/08-system-disk.raw.sha256")"
assert_no_writes
