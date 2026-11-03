# Nightly: the irreplaceable set straight from the pool into the Hetzner offsite repo, one
# snapshot per tree, smallest first, each retried on SFTP drops.
#
# New on NixOS, packaged by ./scripts.nix as `restic-offsite-direct` behind ./sets.sh and
# ./offsite-repo.sh, run by restic-offsite-irreplaceable.service. UGOS only had the weekly copy;
# this set first reached Hetzner by a one-off direct upload (2026-11-03: a copy would have had to
# wait for the USB seed). The two repos chunk with different polynomials. `restic copy` keeps blob
# ids, so copies dedupe with each other, but a direct backup splits the data anew and does not
# dedupe with copied snapshots of the same files. So the weekly copy ships only the main set, and
# this continues the direct chain: the same trees, one snapshot each, host NAS, so restic takes
# the one-off's snapshots as parents and a finished tree is only scanned again.
#
# The first runs take days (~5.5 MB/s uplink). A tree that still fails after its retries does not
# stop the others; the run then ends "incomplete" and fails the unit (pushed via OnFailure), and
# the next run resumes from the packs already stored (offsite-repo.sh: no prune meanwhile). No
# `set -e` on purpose (bashOptions = nounset + pipefail): every exit code is handled below.

RESTIC_BIN=$(command -v restic)
: "${RESTIC_CACHE_DIR:?}"; export RESTIC_CACHE_DIR
: "${EXCLUDE_FILE:?}" # scripts.nix: the repo's exclude list, the same as for the USB backup
# A status line (done, ETA) every 10 minutes: without a terminal restic prints none, and an upload
# that runs for days must not look the same as one that hangs.
export RESTIC_PROGRESS_FPS=0.0016667
LOG="$DIR/offsite-direct.log"
# Everything goes to the log, the outcome per tree to the journal as well (systemctl status, and
# the log tail the OnFailure push carries).
exec 3>&1 >>"$LOG" 2>&1
say(){ echo "$*"; echo "$*" >&3; }
: "${NAS_NOTIFY:?}" # scripts.nix: nas-notify, for a warning that does not fail the run

echo "===== $(date '+%F %T') offsite direct start ====="
# Uploading the same trees twice at once only costs; that run keeps the copy's prune off as well.
if direct_by_hand; then
  say "skipped: a direct upload started by hand is running (restic ... --tag offsite-direct)"
  exit 0
fi
# Before the first upload: a run that dies from here on must leave the state "not complete". The
# first run's start is what the weekly copy measures a missing first complete run against.
stamp "$DIRECT_STATE" "running $(date -Is)" || { say "FAILED: cannot write $DIRECT_STATE"; exit 1; }
if [ ! -s "$DIRECT_FIRST" ]; then
  stamp "$DIRECT_FIRST" "$(date +%s)" || { say "FAILED: cannot write $DIRECT_FIRST"; exit 1; }
fi
failed=() unreadable=()
for tree in "${IRREPLACEABLE[@]}"; do
  # Fails at once: restic would only fail the same way 15 times.
  if [ ! -d "$tree" ]; then say "FAILED: $tree: no such directory"; failed+=("$tree"); continue; fi
  ok=0
  for attempt in $(seq 1 15); do
    echo "--- $tree: attempt $attempt $(date '+%F %T') ---"
    R unlock >/dev/null 2>&1 || true
    # --retry-lock: forget, prune and check hold the exclusive lock (the weekly copy's forget, a
    # manual prune or check); wait for it instead of using up the attempts.
    R --retry-lock 2h backup --host "$SNAPSHOT_HOST" \
      --tag scheduled --tag irreplaceable --tag offsite-direct \
      --exclude-file="$EXCLUDE_FILE" "${IRREPLACEABLE_EXCLUDES[@]}" "$tree"
    rc=$?
    case $rc in
      0) say "ok: $tree"; ok=1; break ;;
      3) say "ok: $tree (some files unreadable, rc=3)"; unreadable+=("$tree"); ok=1; break ;;
      10 | 12) break ;; # no repository / wrong key: retrying does not help
    esac
    echo "$tree: attempt $attempt failed (rc=$rc, connection drop?) — retry in 60s"
    sleep 60
  done
  [ "$ok" = 1 ] || { say "FAILED: $tree (rc=$rc, attempt $attempt)"; failed+=("$tree"); }
done


# A snapshot without some of its files is still a snapshot (rc=3 is no failure), but say so.
if [ "${#unreadable[@]}" -gt 0 ]; then
  "$NAS_NOTIFY" "NAS: restic-offsite-irreplaceable: unreadable files" \
    "restic could not read some files in ${unreadable[*]}; their snapshots lack them (offsite-direct.log)" || true
fi

if [ "${#failed[@]}" = 0 ]; then
  # The age stamp first: if the state write fails after it, the state still says "running".
  if ! stamp "$DIRECT_COMPLETE" "$(date +%s)" || ! stamp "$DIRECT_STATE" "complete $(date -Is)"; then
    say "FAILED: every tree is done, but $DIRECT_COMPLETE or $DIRECT_STATE could not be written"
    exit 1
  fi
  echo "===== $(date '+%F %T') offsite direct done OK ====="
  exit 0
fi
stamp "$DIRECT_STATE" "incomplete $(date -Is) ${failed[*]}"
say "===== $(date '+%F %T') offsite direct INCOMPLETE, not backed up: ${failed[*]} ====="
exit 1
