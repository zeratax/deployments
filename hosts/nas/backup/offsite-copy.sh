# Copy local restic snapshots -> Hetzner offsite repo (SFTP), then prune offsite.
# Resilient to SFTP drops: keepalives + parallel connections + resume-retry loop.
#
# Port of the UGOS /volume2/docker/restic/offsite-copy.sh (see ./ugos-original/offsite-copy.sh),
# packaged by ./scripts.nix as `restic-offsite-copy` behind ./offsite-repo.sh (the connection:
# DIR, KEY, R; the direct upload's state). The deliberate differences are marked "NixOS:". No
# `set -e` on purpose (bashOptions = nounset + pipefail): every step's result is collected, and
# the run fails (exit 1, pushed via OnFailure) if any of them failed.

# NixOS: always the Nix restic (restic.env still names the dead UGOS store path, see backup.sh).
RESTIC_BIN=$(command -v restic)
: "${RESTIC_CACHE_DIR:?}"; export RESTIC_CACHE_DIR
LOG="$DIR/offsite.log"
# NixOS: the outcome goes to the journal as well (the log tail an OnFailure push carries), and a
# warning that does not fail the run is pushed by nas-notify (NAS_NOTIFY, scripts.nix).
exec 3>&1 >>"$LOG" 2>&1
say(){ echo "$*"; echo "$*" >&3; }
: "${NAS_NOTIFY:?}"
failed=() notes=()
echo "===== $(date '+%F %T') offsite copy start ====="

# NixOS: without the USB disk there is nothing to copy, but Hetzner's retention below still runs.
DEV=$(blkid -L tier1-backup 2>/dev/null)
MP=""; [ -n "$DEV" ] && MP=$(findmnt -nfro TARGET "$DEV" 2>/dev/null | head -1)
if [ -z "$MP" ]; then
  if [ -z "$DEV" ]; then why="USB disk (LABEL=tier1-backup) absent"; else why="USB disk $DEV not mounted"; fi
  say "WARN: $why: nothing copied this week"
  "$NAS_NOTIFY" "NAS: restic-offsite: nothing copied" "$why: no local snapshot went to Hetzner this week (offsite.log)" || true
  notes+=("nothing copied")
else
  LOCAL="$MP/restic"
  # NixOS: every local snapshot but the irreplaceable set's (tag irreplaceable, or seed for its
  # one-off seed), named by id. That set reaches this repo by its own nightly backup
  # (offsite-direct.sh): the repos chunk with different polynomials, so copies of its USB snapshots
  # would not dedupe with the direct ones and would store it a second time. By exclusion, not by
  # path: a main-set snapshot that lacks a source (rc=3) has fewer paths and must go all the same,
  # as must anything else that reaches the USB repo. What is offsite already (by `original`),
  # retired path groups included, is skipped by restic.
  # The SFTP link can drop on multi-hour transfers; restic copy is resumable (skips packs
  # already on the remote), so retry — clearing any stale lock first — until it succeeds.
  ok=0
  for attempt in $(seq 1 15); do
    echo "--- copy attempt $attempt $(date '+%F %T') ---"
    R unlock >/dev/null 2>&1 || true
    if ids=$("$RESTIC_BIN" -r "$LOCAL" --password-file "$KEY" snapshots --json \
      | jq -r '.[] | select(any(.tags[]?; . == "irreplaceable" or . == "seed") | not) | .id'); then
      # never `restic copy` without ids: that copies every snapshot, the irreplaceable ones too
      if [ -z "$ids" ]; then echo "no local snapshot to copy"; ok=1; break; fi
      mapfile -t snaps <<<"$ids"
      if R copy --from-repo "$LOCAL" --from-password-file "$KEY" "${snaps[@]}"; then ok=1; break; fi
    fi
    echo "attempt $attempt failed (connection drop?) — retry in 60s"
    sleep 60
  done
  [ "$ok" = 1 ] || failed+=("copy failed after 15 attempts")
fi

# NixOS: the prune waits for the direct upload (offsite-repo.sh): it would delete the packs an
# unfinished tree upload has stored so far. While a direct run is going, forget waits too: it
# needs the exclusive lock that run's backups take turns with. Exit code 11 (no lock: a direct run
# started in between) defers it as well. A deferral is no failure, the next week catches up; any
# other failure fails the run.
R unlock >/dev/null 2>&1 || true
direct=$(direct_status) fr=0
case "$direct" in
  complete) R forget --prune --keep-daily 7 --keep-weekly 4 --keep-monthly 6; fr=$? ;;
  running)
    say "-- direct upload of the irreplaceable set running ($DIRECT_UNIT): forget+prune deferred"
    notes+=("forget+prune deferred") ;;
  *)
    say "-- direct upload $direct: prune deferred, its packs must survive until a run finishes every tree"
    notes+=("prune deferred")
    R forget --keep-daily 7 --keep-weekly 4 --keep-monthly 6; fr=$? ;;
esac
case "$fr" in
  0) ;;
  11) say "-- forget: the repository is locked (a direct run started meanwhile?): deferred"; notes+=("forget deferred: locked") ;;
  *) failed+=("forget/prune rc=$fr") ;;
esac

# NixOS: a direct upload that stops completing must not go unnoticed. The unit's TimeoutStartSec
# ends a run that never ends; this catches the rest (no runs, or runs that keep failing): fail
# once the last complete run is older than MAX_DIRECT_DAYS. Before the first complete run (the
# initial upload takes days) the clock starts at the first run's start, or here, at the first
# copy that finds no run at all.
MAX_DIRECT_DAYS=${MAX_DIRECT_DAYS:-8}
now=$(date +%s)
epoch(){ local v=""; read -r v 2>/dev/null <"$1"; case "$v" in "" | *[!0-9]*) return 1 ;; esac; echo "$v"; }
if last=$(epoch "$DIRECT_COMPLETE"); then
  days=$(( (now - last) / 86400 ))
  [ "$days" -le "$MAX_DIRECT_DAYS" ] || failed+=("the direct upload last completed ${days}d ago (limit ${MAX_DIRECT_DAYS}d)")
else
  if ! first=$(epoch "$DIRECT_FIRST"); then
    first=$now
    stamp "$DIRECT_FIRST" "$now" || failed+=("cannot write $DIRECT_FIRST")
  fi
  days=$(( (now - first) / 86400 ))
  [ "$days" -le "$MAX_DIRECT_DAYS" ] ||
    failed+=("the direct upload has not completed once in the ${days}d since its first start (limit ${MAX_DIRECT_DAYS}d)")
fi

if [ "${#failed[@]}" -gt 0 ]; then
  for f in "${failed[@]}"; do say "FAILED: $f"; done
  say "===== $(date '+%F %T') offsite FAILED ====="
  exit 1
fi
summary=""
for n in "${notes[@]}"; do summary+="${summary:+, }$n"; done
say "===== $(date '+%F %T') offsite done OK${summary:+ ($summary)} ====="
