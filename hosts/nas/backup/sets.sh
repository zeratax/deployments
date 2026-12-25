# What goes into which repo: one definition for backup.sh and offsite-direct.sh (scripts.nix puts
# this file in front of each).
#
# - Main set: USB nightly (backup.sh); Hetzner by the weekly `restic copy` (offsite-copy.sh),
#   which ships every USB snapshot that is not tagged irreplaceable or seed.
# - Irreplaceable set: USB nightly as one path group, tagged irreplaceable (backup.sh); Hetzner
#   nightly by its own `restic backup` straight from the pool, one snapshot per tree, in this
#   order, smallest first (offsite-direct.sh). The shares keep a #recycle bin (Samba recycle VFS)
#   that must not be backed up.
#
# NixOS: the UGOS hostname was `NAS`, the NixOS one is `nas`. restic matches the parent snapshot
# and the forget groups by host, so without this the first run would re-read every source and
# the old snapshots would never age out of their own group.
# shellcheck disable=SC2034 # each script uses only some of these
{
  SNAPSHOT_HOST=NAS
  # jonaa's home: the pool2 subvolume mounted at /home/jonaa, read by its path on the pool2 mount
  # /var/lib/pi-roam: the native Pi Roam (household agents, its store also dumped by backup.sh)
  MAIN_SET=(/volume2/@home/jonaa /volume1/Media/Photos /volume1/Paperless /volume2/docker /var/lib/pi-roam)
  IRREPLACEABLE=(/volume1/Resources /volume1/Games/Saves /volume1/Archive/tm-geoshots /volume1/Projects)
  IRREPLACEABLE_EXCLUDES=(--exclude '**/#recycle')
}
