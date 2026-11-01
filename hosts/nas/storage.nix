# Data pools, exactly as UGOS left them (README.md §Storage stack):
#   4× HDD p2 → md1 RAID5 → LVM → btrfs "pool1" → /volume1 (+ /home = subvol @home)
#   SN850X p2 → md2 RAID1 (1 leg) → LVM → btrfs "pool2" → /volume2
#   USB p1 → btrfs "tier1-backup" → /mnt/tier1-backup
# Nothing here creates, formats or reshapes anything; it assembles and mounts what is
# there. The only writes are share-root modes, snapshots and scrub repairs, all through
# mounted filesystems.
#
# Until the UGACL incompat bit is cleared by hand (phase 4) the stock kernel refuses to
# mount pool1/pool2. Every data mount is therefore `nofail`, and everything that touches
# a pool declares RequiresMountsFor=, so the box still boots to SSH with the pools down.
#
# tests/base.nix re-adds `fileSystems` below to the VM (qemu-vm overrides it), so keep it
# a plain top-level attribute that does not depend on `config`.
{
  config,
  lib,
  pkgs,
  utils,
  ...
}:
let
  pool1 = "/dev/disk/by-uuid/61f5bbb2-4833-496b-875c-7758e10f8910";
  pool2 = "/dev/disk/by-uuid/b5b06d4e-7faf-427e-a517-2646c340ce1a";

  pool1Options = [
    "noatime" # reads must not turn into metadata writes that wake the HDD array
    "nofail"
    # md starts RAID5 once all four members are there; a degraded start waits for the 30 s
    # mdadm-last-resort timer. HDD spin-up plus that fits easily. Cost: if the array does
    # not assemble at all, multi-user.target is reached only after this (samba.target waits
    # for smbd's job, which waits for the mount); SSH and networking are not held up.
    "x-systemd.device-timeout=5min"
    # ~31 TiB without block-group-tree: mount reads every block group item off the HDDs,
    # which can outlast systemd's default 90 s and get the mount killed halfway.
    "x-systemd.mount-timeout=10min"
  ];

  # mdadm --monitor (mdmonitor.service, pulled in by udev for every RAID array) calls this
  # as `<event> <md device> [<member device>]`. There is no mail on this box, so the event
  # goes to the journal (`journalctl -t mdadm-event`) at a priority matching its severity.
  mdadmEvent = pkgs.writeShellScript "mdadm-event" ''
    event=$1 array=$2 member=''${3:-}
    case $event in
      Fail | FailSpare | DegradedArray | SparesMissing) prio=crit ;;
      Rebuild* | SpareActive | MoveSpare | NewArray | TestMessage) prio=notice ;;
      *) prio=warning ;;
    esac
    exec ${pkgs.util-linux}/bin/logger --tag mdadm-event --priority "daemon.$prio" -- \
      "$event on $array''${member:+ (member $member)}"
  '';

  # After the flag clear the share roots are `d--------- root:root` (access used to come
  # from the system.ugacl_self xattr), while everything below them is plain POSIX and
  # mostly jonaa:admin 0770. `z` only adjusts paths that exist and never recurses, so the
  # rules are harmless on an unmounted pool and never walk the 38 TB.
  rootsRules = "50-nas-roots";
  shareRoots = [
    "/volume1/Media"
    "/volume1/Archive"
    "/volume1/Paperless"
    "/volume1/Projects"
    "/volume1/Resources"
    "/volume1/Games"
    "/volume2/Unsorted"
  ];
  rootMode = mode: user: group: { z = { inherit mode user group; }; };

  # systemd-tmpfiles-setup runs once at boot and does not wait for nofail mounts, and the
  # first mount after the flag clear happens by hand. So re-apply the rules each time one
  # of the filesystems is mounted.
  rootsService =
    mountPoint:
    let
      unit = utils.escapeSystemdPath mountPoint;
    in
    lib.nameValuePair "nas-roots-${unit}" {
      description = "Owner and mode of the share/home roots on ${mountPoint}";
      wantedBy = [ "${unit}.mount" ];
      after = [ "${unit}.mount" ];
      unitConfig.RequiresMountsFor = [ mountPoint ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${config.systemd.package}/bin/systemd-tmpfiles --create --prefix=${mountPoint} /etc/tmpfiles.d/${rootsRules}.conf";
      };
    };

  # snapshot_dir must exist; created by the service itself so that it can only ever
  # happen on the mounted pool, never under an empty mount point.
  btrbkOn = mountPoint: {
    unitConfig.RequiresMountsFor = [ mountPoint ];
    serviceConfig.ExecStartPre = [
      "+${pkgs.coreutils}/bin/install -d -m 0750 -o root -g admin ${mountPoint}/@btrbk"
    ];
  };
in
{
  boot.swraid = {
    enable = true;
    # Both arrays carry the same superblock name (NAS:UGREEN-DATA-x86_64-53AA08), so they
    # are identified by UUID only. HOMEHOST <ignore>: the recorded homehost is "NAS", the
    # new hostname is "nas"; without it md would name them as foreign arrays. AUTO -all:
    # assemble only these two, never a stray array from a disk that gets plugged in.
    mdadmConf = ''
      HOMEHOST <ignore>
      AUTO -all
      ARRAY /dev/md1 UUID=164583b8:e16c884d:005d2c82:91bbdc04
      ARRAY /dev/md2 UUID=fb3d12fc:aa3e0f6b:8b45542f:e2c01069
      PROGRAM ${mdadmEvent}
    '';
  };
  # LVM: NixOS defaults (event activation via udev, no thin/cache). The VGs have no system
  # ID and UGOS used no devices file, so they activate as they are.

  fileSystems = {
    "/volume1" = {
      device = pool1;
      fsType = "btrfs";
      options = [ "subvolid=5" ] ++ pool1Options;
    };
    "/home" = {
      device = pool1;
      fsType = "btrfs";
      options = [ "subvol=@home" ] ++ pool1Options; # moving homes to NVMe is a later step
    };
    "/volume2" = {
      device = pool2;
      fsType = "btrfs";
      # No ssd/discard=async: the kernel picks both itself on non-rotational devices that
      # support discard (md and dm pass both through), same as UGOS had them.
      options = [
        "subvolid=5"
        "noatime"
        "nofail"
        "x-systemd.device-timeout=2min"
      ];
    };
    # The restic tier-1 USB disk; may be absent. The backup scripts find it by label/findmnt.
    "/mnt/tier1-backup" = {
      device = "/dev/disk/by-label/tier1-backup";
      fsType = "btrfs";
      options = [
        "noatime"
        "nofail"
        "x-systemd.device-timeout=30s"
      ];
    };
  };

  # Needed for the one-time `ugreen-btrfstune --ugacl 0` in phase 4, and for `--ugacl 1`
  # if we ever roll back to UGOS. Prefixed binaries; the stock btrfs-progs stay in charge.
  environment.systemPackages = [ pkgs.ugreen-btrfs-progs ];

  systemd.tmpfiles.settings.${rootsRules} =
    lib.genAttrs shareRoots (_: rootMode "0770" "jonaa" "admin")
    // {
      # Same treatment for the homes: createHome is off (users.nix), so nothing else ever
      # fixes them. Modes as measured on UGOS.
      "/home/jonaa" = rootMode "0700" "jonaa" "admin";
      "/home/ingo" = rootMode "0770" "ingo" "admin";
    };

  systemd.services =
    lib.listToAttrs (
      map rootsService [
        "/volume1"
        "/volume2"
        "/home"
      ]
    )
    // {
      btrbk-pool1 = btrbkOn "/volume1";
      btrbk-pool2 = btrbkOn "/volume2";
    };

  # Snapshots, replacing UGOS's schedule (daily, keep 30). UGOS's own `@snapshot` tree is
  # left alone. Media is not snapshotted (re-downloadable, and its churn would pin space).
  services.btrbk.instances = {
    pool1.settings = {
      snapshot_preserve_min = "latest";
      snapshot_preserve = "30d";
      volume."/volume1" = {
        snapshot_dir = "@btrbk";
        subvolume = {
          Archive = { };
          Paperless = { };
          Projects = { };
          Resources = { };
          Games = { };
          "@home/jonaa".snapshot_name = "home-jonaa";
          "@home/ingo".snapshot_name = "home-ingo";
        };
      };
    };
    # pool2 is mostly plain directories (/volume2/docker is not a subvolume), so snapshot
    # its top level. That does not descend into nested subvolumes, hence Unsorted on its own.
    pool2.settings = {
      snapshot_preserve_min = "latest";
      snapshot_preserve = "14d";
      snapshot_dir = "/volume2/@btrbk";
      subvolume = {
        "/volume2".snapshot_name = "pool2";
        "/volume2/Unsorted".snapshot_name = "Unsorted";
      };
    };
  };

  services.btrfs.autoScrub = {
    enable = true;
    interval = "monthly";
    # Explicit: the default list would pick /home over /volume1 (same filesystem) and
    # also scrub the SMR USB disk. The units carry RequiresMountsFor=%f themselves.
    fileSystems = [
      "/volume1"
      "/volume2"
    ];
  };
  # qgroups: deliberately untouched (UGOS left quotas on, inconsistent on pool2).
}
