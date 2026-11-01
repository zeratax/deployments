#!/usr/bin/env bash
# One-off: reclaim unreferenced packs in the Hetzner offsite repo.
#
# 2026-08-04: offsite referenced 828.6 GiB across 8 snapshots but occupied 1.6 TiB —
# ~810 GiB of orphaned packs and restic-temp-* files left by the interrupted copies
# of Jul 18 / Aug 2.
#
# --max-unused unlimited => delete fully-unreferenced packs ONLY, repack nothing.
# That matters on a remote repo: repacking a partially-used pack means downloading
# it and uploading the rewritten version. With no repacking this is deletes only.
set -uo pipefail

DIR=/volume2/docker/restic
LOG="$DIR/offsite.log"
H="u628131-sub2@u628131.your-storagebox.de"
export RESTIC_CACHE_DIR="$DIR/cache"
R=/nix/store/dnb7gah65p2rb57d4viamniygfv2l16b-restic-0.19.0/bin/restic
SFTPCMD="ssh -F /dev/null -p 23 -i $DIR/hetzner_ed25519 -o BatchMode=yes \
-o StrictHostKeyChecking=accept-new -o ServerAliveInterval=30 -o ServerAliveCountMax=3 $H -s sftp"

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
