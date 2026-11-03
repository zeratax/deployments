# One-off: reclaim unreferenced packs in the Hetzner offsite repo.
#
# Port of the UGOS /volume2/docker/restic/offsite-prune.sh (see ./ugos-original/offsite-prune.sh),
# packaged by ./scripts.nix as `restic-offsite-prune` behind ./offsite-repo.sh (the connection:
# DIR, R). A MANUAL command (no timer): run it with `sudo restic-offsite-prune` when the offsite
# repo holds far more than its snapshots reference.
#
# 2026-08-04: offsite referenced 828.6 GiB across 8 snapshots but occupied 1.6 TiB —
# ~810 GiB of orphaned packs and restic-temp-* files left by the interrupted copies
# of Jul 18 / Aug 2.
#
# --max-unused unlimited => delete fully-unreferenced packs ONLY, repack nothing.
# That matters on a remote repo: repacking a partially-used pack means downloading
# it and uploading the rewritten version. With no repacking this is deletes only.
#
# NixOS: refused while the direct upload of the irreplaceable set runs, or while its last run did
# not finish every tree (offsite-repo.sh): the packs of an unfinished tree upload are exactly the
# fully-unreferenced ones this deletes. `--force` prunes in the second case anyway (that tree then
# uploads again from scratch, e.g. when a full Storage Box is why it fails), never while one runs.

# NixOS: the key and the log are root-only, say so instead of failing on the first redirect.
if [ "$(id -u)" != 0 ]; then echo "restic-offsite-prune: run as root (sudo restic-offsite-prune)" >&2; exit 1; fi
# Nothing but one optional --force: anything else (--dry-run, say) must not prune for real.
force=0
case "$#:${1:-}" in
  0:) ;;
  1:--force) force=1 ;;
  *) echo "usage: restic-offsite-prune [--force]" >&2; exit 2 ;;
esac

LOG="$DIR/offsite.log"
export RESTIC_CACHE_DIR="$DIR/cache"
# NixOS: the Nix restic (the original hardcoded the UGOS store path).
RESTIC_BIN=$(command -v restic)

direct=$(direct_status)
case "$direct" in
  complete) ;;
  running)
    echo "restic-offsite-prune: the direct upload of the irreplaceable set is running ($DIRECT_UNIT); try again once it is done" >&2
    exit 1 ;;
  *)
    if [ "$force" != 1 ]; then
      echo "restic-offsite-prune: direct upload $direct; a prune now deletes what it has uploaded of the unfinished tree. Let a run finish (systemctl start $DIRECT_UNIT), or --force" >&2
      exit 1
    fi ;;
esac

exec >>"$LOG" 2>&1
echo "===== $(date '+%F %T') offsite prune start (--max-unused unlimited) ====="
[ "$direct" = complete ] || echo "-- --force: direct upload $direct"
R unlock
R prune --max-unused unlimited
rc=$?
echo "===== $(date '+%F %T') offsite prune done (rc=$rc) ====="
exit "$rc"
