# #recycle retention (Jona, 2026-11-01): a file deleted over SMB stays in its share's recycle
# bin for 30 days, counted from the DELETE; then the daily nas-recycle-cleanup purges it.
#
# Counted by ctime, not mtime. vfs_recycle moves a deleted file into the bin with rename(2),
# which stamps the file's ctime with the time of the delete (Linux, btrfs included) and keeps
# its mtime, i.e. the file's own age: purging by mtime would throw out every old file the night
# it was deleted. (The cutover's ownership normalization is a chown: it only makes ctimes
# younger.) A directory is only entered once its own ctime is that old too, because a tree
# moved into a bin by hand (`mv tree '#recycle/x'`, a "reversible delete") is new only at its
# top, and a folder Samba keeps moving deletes into keeps changing: both wait, as a whole, until
# they have been quiet for 30 days. Keeping something too long is fine, purging it early is not.
#
# Files that were in the bins under UGOS get 30 days from the cutover: the first run only
# records its date (/var/lib/nas-recycle-cleanup/epoch, delete it to start over) and for 30 days
# only logs what it would purge; after that, ctimes alone decide.
#
# Scope: the bin of every share samba.nix gives vfs_recycle, derived from its settings (for
# personal_folder's %H: every home under /home). The work is ./recycle-cleanup.py, which never
# follows a symlink, never leaves a bin's filesystem (nested subvolumes and mounts are not
# entered), never removes a bin itself, and refuses a bin that is a symlink, is reached through
# one, or has a filesystem mounted below it. The unit can only write to the bins and its state
# directory (ProtectSystem=strict, and no CAP_SYS_ADMIN to remount that away), runs only while
# their pools are mounted and never mounts one (Requisite+After, see storage.nix), only with a
# clock that timesyncd has synchronized and that is past nas.recycle.notBefore and the last run,
# at idle priority. Per bin it logs what it purged, kept and held back:
# `journalctl -u nas-recycle-cleanup`. tests/base.nix runs it with the VM clock moved from 80
# days back to 92 days ahead, so ctimes really age.
{
  config,
  lib,
  pkgs,
  utils,
  ...
}:
let
  cfg = config.nas.recycle;
  days = 30;
  notify = config.nas.notify;
  samba = config.services.samba.settings;

  # Samba takes "vfs objects" as a list or as one space- (or comma-) separated string.
  vfsObjects =
    value:
    lib.filter (s: builtins.isString s && s != "") (
      lib.concatMap (s: builtins.split "[[:space:],]+" s) (lib.toList value)
    );
  hasRecycle = section: lib.elem "recycle" (vfsObjects (section."vfs objects" or [ ]));

  # The shares with vfs_recycle, and their bins (recycle:repository is relative to the share).
  recycleShares = lib.filterAttrs (name: share: name != "global" && hasRecycle share) samba;
  repository = share: share."recycle:repository" or ".recycle"; # vfs_recycle's default
  # %H is the connecting user's home. Only @ughomeusers get in there (jonaa, ingo); the bin in
  # anyone else's home could only be a bin as well.
  homes = lib.sort lib.lessThan (
    lib.concatMap (user: lib.optional (lib.hasPrefix "/home/" user.home) user.home) (
      lib.attrValues config.users.users
    )
  );
  shareRoots = share: if (share.path or "") == "%H" then homes else [ share.path ];
  bins = lib.unique (
    lib.concatLists (
      lib.mapAttrsToList (_: share: map (root: "${root}/${repository share}") (shareRoots share)) recycleShares
    )
  );

  # The filesystem a bin lives on: the longest declared mount point above it ("/" = none).
  mountPoints = lib.mapAttrsToList (_: fs: fs.mountPoint) config.fileSystems;
  mountOf =
    path:
    lib.foldl' (
      best: m: if lib.hasPrefix "${m}/" path && lib.stringLength m > lib.stringLength best then m else best
    ) "/" mountPoints;
  pools = lib.unique (map mountOf bins);
  poolMounts = map (m: "${utils.escapeSystemdPath m}.mount") pools;

  settings = pkgs.writeText "nas-recycle-cleanup.json" (
    builtins.toJSON {
      inherit days bins;
      inherit (cfg) notBefore;
    }
  );
in
{
  imports = [ ./notify.nix ];

  options.nas.recycle.notBefore = lib.mkOption {
    type = lib.types.ints.unsigned;
    default = 1793491200; # 2026-11-01 00:00 UTC, when this was written
    description = ''
      Unix time below which the clock must be wrong: nas-recycle-cleanup then neither starts its
      grace period nor purges anything (and fails, so it is reported). The VM test sets 0.
    '';
  };

  config = lib.mkIf (bins != [ ]) {
    systemd.services.nas-recycle-cleanup = {
      description = "Purge #recycle files deleted more than ${toString days} days ago";
      requisite = poolMounts;
      after = poolMounts;
      onFailure = [ notify.onFailure ];
      unitConfig = {
        # Second guard: a "pool" that is only a directory on the root disk.
        AssertPathIsMountPoint = pools;
        # Only with a clock NTP vouched for (systemd-timesyncd creates this on its first sync);
        # otherwise the run is skipped, not failed.
        ConditionPathExists = "/run/systemd/timesync/synchronized";
      };
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${lib.getExe pkgs.python3} -I ${./recycle-cleanup.py} ${settings}";
        StateDirectory = "nas-recycle-cleanup";
        # A stopped run (shutdown, systemctl stop) is cut short, not failed: the next one goes on.
        SuccessExitStatus = "SIGTERM";
        Nice = 19;
        CPUSchedulingPolicy = "idle";
        IOSchedulingClass = "idle";
        # Writable: the bins (`-`: one that does not exist yet is skipped) and the state dir.
        ProtectSystem = "strict";
        ReadWritePaths = map (bin: "-${bin}") bins;
        CapabilityBoundingSet = [
          "CAP_DAC_OVERRIDE"
          "CAP_DAC_READ_SEARCH"
          "CAP_FOWNER"
        ];
        NoNewPrivileges = true;
        PrivateTmp = true;
        PrivateDevices = true;
        PrivateNetwork = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        RestrictAddressFamilies = "AF_UNIX";
        RestrictNamespaces = true;
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        SystemCallArchitectures = "native";
        SystemCallFilter = [ "@system-service" ];
      };
    };

    systemd.timers.nas-recycle-cleanup = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "*-*-* 05:00:00";
        RandomizedDelaySec = "30m";
        Persistent = true;
      };
    };

    assertions = [
      {
        # The bins are derived per share. A recycle setting in [global] would give every share
        # (through the inherited "vfs objects", every share without its own) a bin nobody purges.
        assertion =
          !hasRecycle (samba.global or { })
          && !lib.any (lib.hasPrefix "recycle:") (lib.attrNames (samba.global or { }));
        message = "recycle.nix: vfs_recycle belongs on the shares, not in Samba's [global], or nas-recycle-cleanup misses bins.";
      }
    ]
    ++ lib.mapAttrsToList (name: share: {
      assertion =
        ((share.path or "") == "%H" || lib.hasPrefix "/" (share.path or "") && !lib.hasInfix "%" share.path)
        && !lib.hasPrefix "/" (repository share)
        && !lib.hasInfix "%" (repository share)
        && !lib.hasInfix ".." (repository share);
      message = "recycle.nix: share ${name} needs an absolute path without % substitutions (or %H) and a relative recycle:repository, or nas-recycle-cleanup cannot find its bin.";
    }) recycleShares
    ++ map (bin: {
      assertion = mountOf bin != "/";
      message = "recycle.nix: the recycle bin ${bin} is on no declared data mount; nas-recycle-cleanup must never run on the root filesystem.";
    }) bins;
  };
}
