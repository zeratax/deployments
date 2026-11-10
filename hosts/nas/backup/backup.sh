# Tier-1 restic backup: resolve+mount USB by label, dump DBs, back up, prune, check.
#
# Port of the UGOS /volume2/docker/restic/backup.sh (see ./ugos-original/backup.sh), packaged by
# ./scripts.nix as `restic-backup` behind ./sets.sh (SNAPSHOT_HOST and the two path groups).
# Logic is unchanged; the deliberate differences are marked "NixOS:". No `set -e` on purpose
# (scripts.nix passes bashOptions = nounset + pipefail): every step's exit code is captured and
# folded into status.json below. PATH is the packaged runtimeInputs only.

# NixOS: always the Nix restic. restic.env (EnvironmentFile=, which beats Environment= in
# systemd) still names the dead UGOS /nix/store/...-restic-0.19.0, so override it right here.
RESTIC_BIN=$(command -v restic)
# NixOS: set by the wrapper in scripts.nix (the exclude list lives in the repo now).
: "${EXCLUDE_FILE:?}"
: "${RESTIC_PASSWORD_FILE:?}"; : "${RESTIC_USB_LABEL:?}"; : "${RESTIC_REPO_SUBDIR:?}"
DIR=/volume2/docker/restic; DUMPS="$DIR/dumps"; LOG="$DIR/backup.log"
# NixOS: SNAPSHOT_HOST=NAS, the UGOS hostname (sets.sh says why).
exec >>"$LOG" 2>&1
echo "===== $(date '+%F %T') restic backup start ====="
# The disk is mounted at /mnt/tier1-backup by fstab on NixOS; resolving by label and asking
# findmnt stays correct either way, and the fallback mount stays for when it is not mounted.
DEV=$(blkid -L "$RESTIC_USB_LABEL" 2>/dev/null)
if [ -z "$DEV" ]; then echo "backup USB (LABEL=$RESTIC_USB_LABEL) not present — skipping."; exit 0; fi
MP=$(findmnt -nfro TARGET "$DEV" 2>/dev/null | head -1)
if [ -z "$MP" ]; then MP=/mnt/tier1-backup; mkdir -p "$MP"; mount "$DEV" "$MP" || { echo "mount $DEV failed"; exit 1; }; fi
export RESTIC_REPOSITORY="$MP/$RESTIC_REPO_SUBDIR" RESTIC_PASSWORD_FILE
echo "repo: $RESTIC_REPOSITORY"
if ! "$RESTIC_BIN" cat config >/dev/null 2>&1; then echo "repo not initialized — skipping."; exit 0; fi

# A LIVE lock is not a stale lock. `offsite-copy.sh` holds a lock on THIS repo for as long
# as the copy runs (multi-day when the delta is large), and `restic unlock` will NOT clear
# it — unlock only removes locks nobody is refreshing. So detect a running copy first and
# treat this cycle's prune+check as deferred rather than failed.
# History: 2026-08-02 (3 nights lost), 2026-08-03..06, 2026-08-10 — see hosts/nas/NOTES.md.
# NB: restic-offsite is Type=oneshot, so while it runs it sits in "activating", NOT
# "active" — `is-active --quiet` returns 3 for that and would never fire. Match the state
# name instead. Both probes are needed: the unit covers offsite-copy.sh's 60s retry sleeps
# (no restic process exists then), the pgrep covers a copy started by hand outside systemd.
# NixOS: the nightly direct upload (restic-offsite-irreplaceable, offsite-direct.sh) is no copy
# here: it only writes the Hetzner repo and never locks this one.
# NixOS: a one-off seed of the "irreplaceable" set (restic-seed-irreplaceable.service, or a
# `restic backup --tag seed ...` started by hand) holds a lock on this repo for days on the SMR
# USB disk, so it counts as a running copy for the lock handling below, and the nightly run does
# not back that set up a second time meanwhile (see the irreplaceable group).
seed_running(){
  case "$(systemctl is-active restic-seed-irreplaceable.service 2>/dev/null)" in
    active|activating|deactivating) return 0 ;;
  esac
  pgrep -f 'restic.*--tag seed' >/dev/null 2>&1
}
copy_running(){
  case "$(systemctl is-active restic-offsite.service 2>/dev/null)" in
    active|activating|reloading|deactivating) return 0 ;;
  esac
  pgrep -f 'restic.*--from-repo' >/dev/null 2>&1 && return 0
  seed_running && return 0
  return 1
}

# Clear a stale lock left by a crashed/rebooted prior run (else prune+check silently fail),
# but never while a copy is live — there is nothing stale to clear then.
if copy_running; then
  echo "-- offsite copy/seed running: skipping unlock (its lock is live, not stale)"
else
  "$RESTIC_BIN" unlock
fi

mkdir -p "$DUMPS"
# NixOS: a dump is written to a tmp file and replaces the previous one only if the command
# succeeded AND wrote something. The UGOS `docker exec ... > file` truncated the old dump to 0
# bytes whenever the command failed, and restic then snapshotted the empty file as if all was well.
# A failed dump keeps the previous one (stale, but a real dump) and returns 1.
dump_cmd(){
  local name=$1 out tmp; shift
  out="$DUMPS/$name.sql"; tmp="$out.tmp"
  echo "-- dump $name"
  if "$@" >"$tmp" && [ -s "$tmp" ]; then mv -f "$tmp" "$out"; echo "   ok"; return 0; fi
  rm -f "$tmp"; echo "   WARN: $name failed (the previous dump, if any, is kept)"; return 1
}
dump(){ dump_cmd "$1" docker exec "$2" pg_dumpall -U "$3"; }

# NixOS: Immich is a restore target, so this dump is the one that must not fail quietly. While the
# immich_postgres container runs it is the source (before the cutover, and after a rollback); once
# the containers are stopped the native postgres is (IMMICH-CUTOVER.md), but only if it holds the
# restored database: the empty one the module sets up would otherwise be dumped over the real
# dump. A failure here makes the whole run "failed" (see the status block below).
immich_dump_failed=0
if [ "$(docker inspect -f '{{.State.Running}}' immich_postgres 2>/dev/null)" = true ]; then
  dump immich immich_postgres postgres || immich_dump_failed=1
elif [ "$(runuser -u postgres -- psql -h /run/postgresql -d immich -Atc "select to_regclass('public.asset')" 2>/dev/null || true)" = asset ]; then
  # Without paperless: that database has its own dump (below), so immich.sql holds no paperless
  # data and a paperless failure is not blamed on Immich.
  dump_cmd immich runuser -u postgres -- pg_dumpall -h /run/postgresql --exclude-database=paperless || immich_dump_failed=1
else
  echo "-- dump immich"
  echo "   WARN: immich failed: no running immich_postgres container and no restored native database"
  immich_dump_failed=1
fi
# NixOS: Paperless the same way (PAPERLESS-CUTOVER.md). Its database is the only index of
# /volume1/Paperless/media (titles, tags, owners, which file is which document), so a failed dump
# fails the run too. The native one counts as restored only with documents in it: the module's
# fresh database (or one a premature start migrated) has the table, but no rows.
paperless_dump_failed=0
if [ "$(docker inspect -f '{{.State.Running}}' paperless-db 2>/dev/null)" = true ]; then
  dump paperless paperless-db paperless || paperless_dump_failed=1
elif [ "$(runuser -u postgres -- psql -h /run/postgresql -d paperless -Atc "select count(*) > 0 from documents_document" 2>/dev/null || true)" = t ]; then
  dump_cmd paperless runuser -u postgres -- pg_dump -h /run/postgresql --create paperless || paperless_dump_failed=1
else
  echo "-- dump paperless"
  echo "   WARN: paperless failed: no running paperless-db container and no restored native database"
  paperless_dump_failed=1
fi
dump jellystat jellystat-db jellystat

echo "-- dump archive-browser (sqlite)"
python3 - <<'EOF' && echo "   ok" || echo "   WARN: archive-browser failed"
import sqlite3
src = sqlite3.connect("file:/volume2/docker/archive-browser/archive.db?mode=ro", uri=True)
dst = sqlite3.connect("/volume2/docker/restic/dumps/archive-browser.db")
with dst:
    src.backup(dst)
dst.close(); src.close()
EOF

"$RESTIC_BIN" backup --tag scheduled --host "$SNAPSHOT_HOST" --exclude-file="$EXCLUDE_FILE" \
  "${MAIN_SET[@]}"
rc_main=$?

# NixOS: the small irreplaceable shares were in no restic set at all (README § Decisions). A
# separate path group, so the main set above keeps its own parent snapshot; the shares' #recycle
# bins stay out (IRREPLACEABLE_EXCLUDES, sets.sh).
# While the seed job is still uploading that very data (one restic call per directory), a second
# backup of it would only fight the seed for the SMR disk: skip the group this cycle, say so, and
# report it in status.json ("irreplaceable_skipped"). The seed's snapshots are per directory, so
# the first run after it has no parent: it reads and hashes everything, dedup keeps the writes small.
irr_skipped=false
if seed_running; then
  echo "-- seed job running: skipping the irreplaceable group this cycle"
  rc_irr=0; irr_skipped=true
else
  "$RESTIC_BIN" backup --tag scheduled --tag irreplaceable --host "$SNAPSHOT_HOST" \
    --exclude-file="$EXCLUDE_FILE" "${IRREPLACEABLE_EXCLUDES[@]}" \
    "${IRREPLACEABLE[@]}"
  rc_irr=$?
fi

# One rc for both groups: a real failure (anything but 0/3) in either one wins, else 3 if either
# saw unreadable files, else 0. status.json keeps the two raw codes next to it.
rc=0
for r in "$rc_main" "$rc_irr"; do
  case "$r" in
    0) ;;
    3) [ "$rc" = 0 ] && rc=3 ;;
    *) rc=$r; break ;;
  esac
done
echo "-- backup groups: main rc=$rc_main, irreplaceable rc=$rc_irr (skipped=$irr_skipped) -> rc=$rc"

if copy_running; then
  echo "-- offsite copy/seed in progress: deferring forget+check (live lock; unlock would not help)"
  fr=-1; ck=-1
else
  "$RESTIC_BIN" forget --prune --keep-daily 7 --keep-weekly 4 --keep-monthly 6; fr=$?
  "$RESTIC_BIN" check --read-data-subset=2%; ck=$?
  # A copy that started mid-run takes the lock out from under us: same situation, same verdict.
  if copy_running && [ "$fr" = 11 ] && [ "$ck" = 11 ]; then
    echo "-- offsite copy started mid-run: treating forget/check rc=11 as deferred"
    fr=-1; ck=-1
  fi
fi

# Age of the last SUCCESSFUL verify. A single deferred night is routine; a deferral that
# never resolves means the copy is stuck, and that must still go red. This is also the
# stale-lock age signal the home-briefing page asked for on 2026-08-10.
VSTATE="$DIR/.verify-state"
[ "$ck" = 0 ] && date +%s >"$VSTATE"
last_ok=$(cat "$VSTATE" 2>/dev/null); case "$last_ok" in ''|*[!0-9]*) last_ok=0;; esac
if [ "$last_ok" -gt 0 ]; then
  days_unverified=$(( ( $(date +%s) - last_ok ) / 86400 ))
else
  days_unverified=-1
fi

echo "===== $(date '+%F %T') done: backup=$rc forget=$fr check=$ck unverified=${days_unverified}d ====="

# restic backup exit 3 = a snapshot WAS created, but some source files couldn't be read
# (live/transient files in the docker volumes — sockets, in-flight DB files). That's a
# warning, not a backup failure — don't fail the unit on it. Codes 1/2 are real failures.
# fr/ck = -1 means "deferred — an offsite copy holds the lock". Also not a failure, until
# it has gone on long enough that verification is genuinely overdue.
MAX_UNVERIFIED_DAYS=${MAX_UNVERIFIED_DAYS:-8}
status=success; note=""; remedy=""
if [ "$rc" != 0 ] && [ "$rc" != 3 ]; then
  echo "WARN: backup step FAILED (rc=$rc)"
  status=failed; note="backup step failed (rc=$rc; main=$rc_main, irreplaceable=$rc_irr)"
elif [ "$fr" = -1 ]; then
  status=deferred
  note="offsite copy holds a live lock — this cycle's prune + verify were skipped"
  remedy="none needed: wait for restic-offsite (or the running seed job) to finish. 'restic unlock' does NOT clear a live lock."
  if [ "$days_unverified" -gt "$MAX_UNVERIFIED_DAYS" ]; then
    status=failed
    note="repo unverified for ${days_unverified}d (limit ${MAX_UNVERIFIED_DAYS}d) — the offsite copy has held the lock too long"
    remedy="check 'systemctl status restic-offsite'; stop it to let prune+check run."
  fi
  echo "NOTE: $note"
elif [ "$fr" != 0 ] || [ "$ck" != 0 ]; then
  echo "WARN: a step FAILED (backup=$rc forget=$fr check=$ck)"
  status=failed; note="forget/check failed (forget=$fr check=$ck)"
  if [ "$fr" = 11 ] || [ "$ck" = 11 ]; then
    remedy="repo locked with NO copy running — that is a genuine stale lock: 'restic unlock'."
  fi
elif [ "$rc" = 3 ]; then
  echo "NOTE: backup rc=3 — some source files unreadable, snapshot still created (treated as success)."
  note="some source files unreadable (rc=3; main=$rc_main, irreplaceable=$rc_irr); snapshot still created"
fi

# NixOS: a failed Immich dump fails the run, whatever restic said: the snapshot exists but does not
# hold a fresh copy of the one database that cannot be rebuilt from the pools. (Paperless below.)
if [ "$immich_dump_failed" = 1 ]; then
  echo "WARN: immich dump FAILED, marking the run failed"
  status=failed
  note="${note:+$note; }immich database dump failed (the previous immich.sql was kept)"
  remedy="${remedy:+$remedy; }check 'docker ps' and 'journalctl -u postgresql', then run restic-backup again."
fi

if [ "$paperless_dump_failed" = 1 ]; then
  echo "WARN: paperless dump FAILED, marking the run failed"
  status=failed
  note="${note:+$note; }paperless database dump failed (the previous paperless.sql was kept)"
  remedy="${remedy:+$remedy; }check 'docker ps' and 'journalctl -u postgresql', then run restic-backup again."
fi

# World-readable status.json for the home-briefing dashboard. The restic dir is root-only,
# so write one level up in /volume2/docker (jonaa/docker-group readable). Never fatal.
# NixOS: backup_rc is the folded rc; backup_main_rc / backup_irreplaceable_rc / irreplaceable_skipped
# are new, additive.
"$RESTIC_BIN" snapshots --json >"$DUMPS/.snaps.json" 2>/dev/null || true
python3 - "$rc" "$fr" "$ck" "$status" "$days_unverified" "$note" "$remedy" "$rc_main" "$rc_irr" "$irr_skipped" <<'PYEOF' || true
import json, sys, os, datetime
rc, fr, ck, status, days, note, remedy, rc_main, rc_irr, irr_skipped = sys.argv[1:11]
try:
    snaps = json.load(open("/volume2/docker/restic/dumps/.snaps.json"))
except Exception:
    snaps = []
latest = snaps[-1] if snaps else {}
deferred = ck == "-1"
out = {
    "job": "restic-backup",
    "result": status,
    "backup_rc": int(rc),
    "backup_main_rc": int(rc_main),
    "backup_irreplaceable_rc": int(rc_irr),
    "irreplaceable_skipped": irr_skipped == "true",
    # A deferred step never ran, so it has no real exit code. Keep reporting 11 ("failed to
    # lock the repository") for consumers that already key on that, and carry the real story
    # in "deferred" / "check" / "remedy" so the dashboard stops advising `restic unlock`.
    "forget_rc": 11 if deferred else int(fr),
    "check_rc": 11 if deferred else int(ck),
    "deferred": deferred,
    "snapshot_count": len(snaps),
    "latest_snapshot_time": latest.get("time"),
    "latest_snapshot_id": latest.get("short_id"),
    "check": "deferred" if deferred else ("ok" if ck == "0" else "failed"),
    "days_unverified": int(days),
    "note": note,
    "remedy": remedy,
    "generated_at": datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
}
p = "/volume2/docker/restic-status.json"
tmp = p + ".tmp"
with open(tmp, "w") as f:
    json.dump(out, f, indent=2)
os.replace(tmp, p)
os.chmod(p, 0o644)
PYEOF

[ "$status" = failed ] && exit 1
exit 0
