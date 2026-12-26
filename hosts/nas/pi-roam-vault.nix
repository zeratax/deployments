# The atlas vault (Obsidian, jonaa's, kept in sync by atlas-sync) for Pi Roam. Replaced the
# 15-minute copies of pi-roam-sync.nix on 2026-12-26 (design: vault "hosts/nas/Pi Roam on NixOS" § 5).
# - /var/lib/pi-roam/atlas (~/atlas in Roam's main sessions): the whole vault, read-write, as an
#   idmapped bind mount of /home/jonaa/atlas. roam sees jonaa's files as its own, and what roam
#   writes lands on disk as jonaa:admin, so atlas-sync uploads it like jonaa's own edits and every
#   device gets it. Folder VMs get chosen subfolders of this mount instead (roam-vms.nix).
# - Snapshots: the vault is part of jonaa's home, which btrbk snapshots hourly (kept 48 h) and daily
#   (kept 30 days) (storage.nix), because what agents write here reaches every device.
# - restic reads the vault once, inside the home; backup/exclude.txt keeps this mount out.
{ config, utils, ... }:
let
  vault = "/home/jonaa/atlas";
  where = "/var/lib/pi-roam/atlas"; # pi-roam.nix's home
  unit = "${utils.escapeSystemdPath where}.mount";
  id = toString;
  inherit (config.users.users.jonaa) uid;
  admin = config.users.groups.admin.gid;
  roam = config.users.users.roam.uid;
  roamGroup = config.users.groups.roam.gid;
in
{
  systemd.mounts = [
    {
      description = "The atlas vault for Pi Roam (jonaa's files, seen as roam's)";
      what = vault;
      inherit where;
      type = "none";
      # mount(8) gets Options= as one argument, so the two maps can be separated by a space (an
      # fstab line could not hold it).
      options = "bind,X-mount.idmap=u:${id uid}:${id roam}:1 g:${id admin}:${id roamGroup}:1";
      # Before local-fs.target, i.e. before tmpfiles at boot: microvm.nix's rules for the VM shares
      # below it must find the vault, not make empty directories under the mount point.
      wantedBy = [ "local-fs.target" ];
      unitConfig = {
        RequiresMountsFor = vault;
        ConditionPathIsDirectory = vault;
      };
    }
  ];

  # Wants, not Requires: Roam runs without the vault (e.g. when the NVMe with jonaa's home is missing).
  systemd.services.pi-roam = {
    wants = [ unit ];
    after = [ unit ];
  };
}
