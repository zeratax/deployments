# What goes into which repo: one definition for backup.sh, offsite-copy.sh and offsite-direct.sh
# (scripts.nix puts this file in front of each).
#
# - Main set: USB nightly (backup.sh); Hetzner by the weekly `restic copy` of exactly this path
#   group (offsite-copy.sh). The copy ships the snapshots that hold ALL of these paths, so after a
#   path is added it no longer ships the ones made before (copy those by id if they matter).
# - Irreplaceable set: USB nightly as one path group (backup.sh); Hetzner nightly by its own
#   `restic backup` straight from the pool, one snapshot per tree, in this order, smallest first
#   (offsite-direct.sh). The shares keep a #recycle bin (Samba recycle VFS) that must not be
#   backed up.
#
# NixOS: the UGOS hostname was `NAS`, the NixOS one is `nas`. restic matches the parent snapshot
# and the forget groups by host, so without this the first run would re-read every source and
# the old snapshots would never age out of their own group.
# shellcheck disable=SC2034 # each script uses only some of these
{
  SNAPSHOT_HOST=NAS
  MAIN_SET=(/volume1/@home/jonaa /volume1/Media/Photos /volume1/Paperless /volume2/docker)
  IRREPLACEABLE=(/volume1/Resources /volume1/Games/Saves /volume1/Archive/tm-geoshots /volume1/Projects)
  IRREPLACEABLE_EXCLUDES=(--exclude '**/#recycle')
}
