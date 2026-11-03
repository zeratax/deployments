# Copy the main set's local restic snapshots -> Hetzner offsite repo (SFTP), then prune offsite.
# Resilient to SFTP drops: keepalives + parallel connections + resume-retry loop.
#
# Port of the UGOS /volume2/docker/restic/offsite-copy.sh (see ./ugos-original/offsite-copy.sh),
# packaged by ./scripts.nix as `restic-offsite-copy` behind ./sets.sh and ./offsite-repo.sh (the
# connection: DIR, KEY, R). The deliberate differences are marked "NixOS:". No `set -e` on
# purpose (bashOptions = nounset + pipefail): the retry loop below handles failures itself.

# NixOS: always the Nix restic (restic.env still names the dead UGOS store path, see backup.sh).
RESTIC_BIN=$(command -v restic)
: "${RESTIC_CACHE_DIR:?}"; export RESTIC_CACHE_DIR
LOG="$DIR/offsite.log"
exec >>"$LOG" 2>&1
echo "===== $(date '+%F %T') offsite copy start ====="
DEV=$(blkid -L tier1-backup 2>/dev/null); [ -z "$DEV" ] && { echo "USB absent — skip"; exit 0; }
MP=$(findmnt -nfro TARGET "$DEV" 2>/dev/null | head -1); [ -z "$MP" ] && { echo "USB not mounted — skip"; exit 0; }
LOCAL="$MP/restic"

# NixOS: the main set's path group only (sets.sh). The irreplaceable set reaches this repo by its
# own nightly backup (offsite-direct.sh): the repos chunk with different polynomials, so copies
# of its USB snapshots would not dedupe with the direct ones and would store the set a second
# time. --path matches the snapshots that hold ALL the given paths; --host is the UGOS hostname
# every snapshot carries (and beats a RESTIC_HOST in restic.env). Snapshots already offsite,
# retired path groups included, stay as they are.
copy_filter=(--host "$SNAPSHOT_HOST")
for p in "${MAIN_SET[@]}"; do copy_filter+=(--path "$p"); done

# The SFTP link can drop on multi-hour transfers; restic copy is resumable (skips packs
# already on the remote), so retry — clearing any stale lock first — until it succeeds.
ok=0
for attempt in $(seq 1 15); do
  echo "--- copy attempt $attempt $(date '+%F %T') ---"
  R unlock >/dev/null 2>&1 || true
  if R copy --from-repo "$LOCAL" --from-password-file "$KEY" "${copy_filter[@]}"; then ok=1; break; fi
  echo "attempt $attempt failed (connection drop?) — retry in 60s"
  sleep 60
done
if [ "$ok" != 1 ]; then echo "===== $(date '+%F %T') offsite FAILED after retries ====="; exit 1; fi

# NixOS: the prune waits for the direct upload (offsite-repo.sh): it would delete the packs an
# unfinished tree upload has stored so far. While a direct run is going, forget waits too: it
# takes the exclusive lock that run's backups need. A deferral is not a failure; the next week's
# run catches up.
direct=$(direct_status)
case "$direct" in
  complete)
    R forget --prune --keep-daily 7 --keep-weekly 4 --keep-monthly 6
    echo "===== $(date '+%F %T') offsite done OK =====" ;;
  running)
    echo "-- direct upload of the irreplaceable set running ($DIRECT_UNIT): forget+prune deferred"
    echo "===== $(date '+%F %T') offsite done OK (forget+prune deferred) =====" ;;
  *)
    echo "-- direct upload $direct: prune deferred, its packs must survive until a run finishes every tree"
    R forget --keep-daily 7 --keep-weekly 4 --keep-monthly 6
    echo "===== $(date '+%F %T') offsite done OK (prune deferred) =====" ;;
esac
