# One-off: reclaim unreferenced packs in the Hetzner offsite repo.
#
# Port of the UGOS /volume2/docker/restic/offsite-prune.sh (see ./ugos-original/offsite-prune.sh),
# packaged by ./scripts.nix as `restic-offsite-prune`. A MANUAL command (no timer): run it with
# `sudo restic-offsite-prune` when the offsite repo holds far more than its snapshots reference.
#
# 2026-08-04: offsite referenced 828.6 GiB across 8 snapshots but occupied 1.6 TiB —
# ~810 GiB of orphaned packs and restic-temp-* files left by the interrupted copies
# of Jul 18 / Aug 2.
#
# --max-unused unlimited => delete fully-unreferenced packs ONLY, repack nothing.
# That matters on a remote repo: repacking a partially-used pack means downloading
# it and uploading the rewritten version. With no repacking this is deletes only.

# NixOS: the key and the log are root-only, say so instead of failing on the first redirect.
if [ "$(id -u)" != 0 ]; then echo "restic-offsite-prune: run as root (sudo restic-offsite-prune)" >&2; exit 1; fi

DIR=/volume2/docker/restic
LOG="$DIR/offsite.log"
H="u628131-sub2@u628131.your-storagebox.de"
export RESTIC_CACHE_DIR="$DIR/cache"
# NixOS: the Nix restic (the original hardcoded the UGOS store path).
R=$(command -v restic)
SFTPCMD="ssh -F /dev/null -p 23 -i $DIR/hetzner_ed25519 -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ServerAliveInterval=30 -o ServerAliveCountMax=3 $H -s sftp"

OFF() {
    "$R" -r "sftp:$H:restic-offsite" -o sftp.command="$SFTPCMD" \
        -o sftp.connections=4 --password-file "$DIR/backup.key" "$@"
}

exec >>"$LOG" 2>&1
echo "===== $(date '+%F %T') offsite prune start (--max-unused unlimited) ====="
OFF unlock
OFF prune --max-unused unlimited
rc=$?
echo "===== $(date '+%F %T') offsite prune done (rc=$rc) ====="
exit "$rc"
