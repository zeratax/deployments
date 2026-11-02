#!/usr/bin/env bash
# shellcheck disable=SC2015 # ok/bad always return 0, so `cond && ok || bad` is a safe if/else
# verify-image.sh: check the stored UGOS system-disk image from step 08 on the receiving host
# (surface) before anyone relies on it: the RUNBOOK's phase-4 gate. Runs as a normal user:
#  1. the stored file hashes like the stream the NAS sent (age, or zst with 08 --plain);
#  2. one streamed pass of `age -d | zstd -dc`: every zstd frame decodes with its checksum,
#     and the decrypted and decompressed streams hash like the NAS's zst, raw and re-read
#     hashes (the re-read proves the source was quiescent);
#  3. `sgdisk -v` on a sparse skeleton that holds only the primary and the backup GPT;
#  4. every partition, extracted as a sparse file into a private tmpfs dir, one at a time and
#     deleted right after: `e2fsck -fn` for ext2/3/4, `fsck.vfat -n` for vfat.
# Trade-off: the image holds secrets, so the plaintext only ever lives in pipes and RAM, never
# on this disk. A partition larger than the free tmpfs (UGOS's 109 GiB /overlay on a 15 GiB
# laptop) is skipped and listed; step 08 already checked every partition of the byte-identical
# source on the NAS. `--workdir DIR` on a disk checks those here too, with plaintext on that
# disk until each check ends. (Not `losetup -rP`: its partition nodes are root:disk, so every
# check would need root; extracted files need none.)
#
# Usage: verify-image.sh [-i IDENTITY] [--workdir DIR] --hashes FILE IMAGE
#   IMAGE      ugos-system-....img.zst.age (or the .img.zst of 08 --plain)
#   --hashes   the NAS's /run/dryrun/08-system-disk.sha256 ("<sha256>  raw|zst|age|reread")
#   -i         age identity (default ~/.config/sops/age/keys.txt)
#   --workdir  where partitions are extracted (default: a private directory in /dev/shm)
# Tools come from nixpkgs via `nix shell` unless they are all on PATH already.
set -euo pipefail

tools=(age zstd sgdisk sfdisk blkid e2fsck fsck.vfat jq sha256sum truncate df)
for t in "${tools[@]}"; do
	command -v "$t" >/dev/null && continue
	[[ -z ${VERIFY_IMAGE_REEXEC:-} ]] || {
		echo "verify-image: $t is still missing" >&2
		exit 2
	}
	export VERIFY_IMAGE_REEXEC=1
	exec nix shell nixpkgs#age nixpkgs#zstd nixpkgs#gptfdisk nixpkgs#util-linux nixpkgs#e2fsprogs \
		nixpkgs#dosfstools nixpkgs#jq nixpkgs#coreutils -c bash "$0" "$@"
done

identity=${HOME:-/root}/.config/sops/age/keys.txt workdir=/dev/shm hashes='' image=''
while (($#)); do
	case $1 in
	-i | --workdir | --hashes)
		[[ -n ${2:-} ]] || {
			echo "verify-image: $1 needs a value" >&2
			exit 2
		}
		case $1 in
		-i) identity=$2 ;;
		--workdir) workdir=$2 ;;
		--hashes) hashes=$2 ;;
		esac
		shift
		;;
	-*)
		echo "verify-image: unknown option $1" >&2
		exit 2
		;;
	*) image=$1 ;;
	esac
	shift
done
if [[ ! -r $image || ! -r $hashes ]]; then
	echo "usage: $0 [-i IDENTITY] [--workdir DIR] --hashes FILE IMAGE" >&2
	exit 2
fi

fails=0 warns=0 checked=() skipped=()
ok() { echo "PASS  $*"; }
bad() {
	echo "FAIL  $*"
	fails=$((fails + 1))
}
warn() {
	echo "WARN  $*"
	warns=$((warns + 1))
}
note() { echo "INFO  $*"; }
want() { awk -v l="$1" '$2 == l { print $1 }' "$hashes"; }
enc=0
[[ $image == *.age ]] && enc=1
if ((enc)) && [[ ! -r $identity ]]; then
	echo "verify-image: cannot read the age identity $identity (-i)" >&2
	exit 2
fi
zst_stream() { # the zstd stream of the image on stdout
	if ((enc)); then age -d -i "$identity" "$image"; else cat "$image"; fi
}

umask 077
work=$(mktemp -d "$workdir/verify-image.XXXXXX")
trap 'rm -rf "$work"' EXIT
note "work directory $work ($(df -h --output=fstype,avail "$work" | tail -1 | xargs))"

# --- 1. the stored file is what the NAS sent ----------------------------------------------
label=zst
((enc)) && label=age
stored=$(sha256sum <"$image" | cut -d' ' -f1)
[[ -n $(want "$label") && $stored == "$(want "$label")" ]] && ok "stored file == the NAS's $label stream ($stored)" ||
	bad "stored file hashes $stored, the NAS sent $label $(want "$label")"

# --- 2. one pass: decrypt, decompress (frame checksums), hash; keep both GPT copies ----------
mkfifo "$work/zst" "$work/head" "$work/tail" "$work/count"
sha256sum <"$work/zst" | cut -d' ' -f1 >"$work/zst.sha" &
p1=$!
{
	head -c $((1 << 20)) >"$work/head.bin"
	cat >/dev/null
} <"$work/head" &
p2=$!
tail -c $((1 << 20)) <"$work/tail" >"$work/tail.bin" &
p3=$!
wc -c <"$work/count" >"$work/size" &
p4=$!
rc=0
zst_stream | tee "$work/zst" | zstd -dcq | tee "$work/head" "$work/tail" "$work/count" |
	sha256sum | cut -d' ' -f1 >"$work/raw.sha" || rc=$?
wait "$p1" "$p2" "$p3" "$p4"
((rc == 0)) && ok "decrypted and decompressed cleanly (every zstd frame checksum matched)" ||
	bad "the decrypt/decompress pass failed (exit $rc)"
[[ $(cat "$work/zst.sha") == "$(want zst)" ]] && ok "zstd stream == the NAS's zst hash" ||
	bad "zstd stream hashes $(cat "$work/zst.sha"), the NAS had $(want zst)"
raw=$(cat "$work/raw.sha")
[[ $raw == "$(want raw)" ]] && ok "raw image == the NAS's raw-stream hash ($raw)" ||
	bad "raw image hashes $raw, the NAS's raw stream $(want raw)"
[[ $raw == "$(want reread)" ]] && ok "raw image == the NAS's second read of the quiescent source" ||
	bad "raw image differs from the NAS's second read ($(want reread))"
size=$(tr -d ' ' <"$work/size")
note "raw image: $size bytes ($((size >> 30)) GiB)"

# --- 3. GPT, on a sparse skeleton of the disk holding only its first and last MiB -----------
truncate -s "$size" "$work/skeleton"
dd if="$work/head.bin" of="$work/skeleton" conv=notrunc status=none
dd if="$work/tail.bin" of="$work/skeleton" conv=notrunc status=none oflag=seek_bytes \
	seek=$((size - $(stat -c %s "$work/tail.bin")))
gpt=$(sgdisk -v "$work/skeleton" 2>&1 || true)
grep -q 'No problems found' <<<"$gpt" && ok "sgdisk -v: primary and backup GPT consistent" || {
	bad "sgdisk -v reports problems:"
	printf '%s\n' "$gpt" | sed 's/^/      /'
}
json=$(sfdisk -J "$work/skeleton")
ss=$(jq -r '.partitiontable.sectorsize // 512' <<<"$json")
mapfile -t parts < <(jq -r '.partitiontable.partitions[] | "\(.node | capture("(?<n>[0-9]+)$").n) \(.start) \(.size)"' <<<"$json")
rm -f "$work/skeleton"
note "${#parts[@]} partitions"

# --- 4. each partition: extract (sparse, RAM), probe, fsck read-only, delete ---------------
for p in "${parts[@]}"; do
	read -r num start sectors <<<"$p"
	off=$((start * ss)) bytes=$((sectors * ss))
	avail=$(df --output=avail -B1 "$work" | tail -1 | tr -d ' ')
	if ((bytes > avail)); then
		note "p$num: $((bytes >> 20)) MiB does not fit into $workdir ($((avail >> 20)) MiB free): not checked here"
		skipped+=("p$num")
		continue
	fi
	part=$work/p$num
	# dd stops after the partition; age and zstd then die of SIGPIPE, so only dd's status counts.
	set +e +o pipefail
	zst_stream 2>/dev/null | zstd -dcq 2>/dev/null |
		dd of="$part" bs=1M iflag=skip_bytes,count_bytes,fullblock skip="$off" count="$bytes" conv=sparse status=none
	st=("${PIPESTATUS[@]}")
	set -e -o pipefail
	if ((st[2] != 0)) || [[ $(stat -c %s "$part") != "$bytes" ]]; then
		bad "p$num: could not extract $bytes bytes at offset $off (dd exit ${st[2]})"
		rm -f "$part"
		continue
	fi
	type=$(blkid -p -o value -s TYPE "$part" 2>/dev/null || true)
	case $type in
	ext2 | ext3 | ext4) cmd=(e2fsck -fn "$part") ;;
	vfat) cmd=(fsck.vfat -n "$part") ;;
	*)
		note "p$num: ${type:-no filesystem} ($((bytes >> 20)) MiB), nothing to check"
		rm -f "$part"
		continue
		;;
	esac
	out=$("${cmd[@]}" 2>&1) && prc=0 || prc=$?
	rm -f "$part"
	checked+=("p$num")
	if ((prc == 0)); then
		ok "p$num ($type, $((bytes >> 20)) MiB): ${cmd[0]} ${cmd[1]} clean"
	elif grep -Eq 'skipping journal recovery|Dirty bit is set' <<<"$out"; then
		warn "p$num ($type): not unmounted cleanly, so ${cmd[0]} is inconclusive (exit $prc)"
	else
		bad "p$num ($type): ${cmd[0]} exited $prc:"
		printf '%s\n' "$out" | tail -20 | sed 's/^/      /'
	fi
done

echo
note "checked here: ${checked[*]:-none}; not checked here: ${skipped[*]:-none} (step 08's log covers them on the NAS)"
if ((fails == 0)); then
	# The cutover installer's 05 takes this hash as --image-verified: only a passing check prints it.
	echo "VERIFIED raw sha256 $raw"
	echo "RESULT: PASS ($warns warnings)"
else
	echo "RESULT: FAIL ($fails failures, $warns warnings)"
	exit 1
fi
