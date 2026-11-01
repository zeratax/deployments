#!/usr/bin/env bash
# Copy local restic snapshots -> Hetzner offsite repo (SFTP), then prune offsite.
# Resilient to SFTP drops: keepalives + parallel connections + resume-retry loop.
set -uo pipefail
: "${RESTIC_BIN:?}"; : "${RESTIC_CACHE_DIR:?}"; export RESTIC_CACHE_DIR
DIR=/volume2/docker/restic; KEY="$DIR/backup.key"; LOG="$DIR/offsite.log"
H="u628131-sub2@u628131.your-storagebox.de"
SFTPCMD="ssh -F /dev/null -p 23 -i $DIR/hetzner_ed25519 -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ServerAliveInterval=30 -o ServerAliveCountMax=3 $H -s sftp"
DEST="sftp:$H:restic-offsite"
R(){ "$RESTIC_BIN" -r "$DEST" -o sftp.command="$SFTPCMD" -o sftp.connections=4 --password-file "$KEY" "$@"; }
exec >>"$LOG" 2>&1
echo "===== $(date '+%F %T') offsite copy start ====="
DEV=$(blkid -L tier1-backup 2>/dev/null); [ -z "$DEV" ] && { echo "USB absent — skip"; exit 0; }
MP=$(findmnt -nfro TARGET "$DEV" 2>/dev/null | head -1); [ -z "$MP" ] && { echo "USB not mounted — skip"; exit 0; }
LOCAL="$MP/restic"

# The SFTP link can drop on multi-hour transfers; restic copy is resumable (skips packs
# already on the remote), so retry — clearing any stale lock first — until it succeeds.
ok=0
for attempt in $(seq 1 15); do
  echo "--- copy attempt $attempt $(date '+%F %T') ---"
  R unlock >/dev/null 2>&1 || true
  if R copy --from-repo "$LOCAL" --from-password-file "$KEY"; then ok=1; break; fi
  echo "attempt $attempt failed (connection drop?) — retry in 60s"
  sleep 60
done
if [ "$ok" != 1 ]; then echo "===== $(date '+%F %T') offsite FAILED after retries ====="; exit 1; fi

R forget --prune --keep-daily 7 --keep-weekly 4 --keep-monthly 6
echo "===== $(date '+%F %T') offsite done OK ====="
