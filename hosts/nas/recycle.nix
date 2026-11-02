# #recycle retention (Jona, 2026-11-01): a file deleted over SMB stays in its share's recycle
# bin for 30 days, counted from the DELETE; then the daily nas-recycle-cleanup purges it.
#
# Counted by ctime, not mtime. vfs_recycle moves a deleted file into the bin with rename(2),
# which stamps the file's ctime with the time of the delete (Linux, btrfs included) and keeps
# its mtime, i.e. the file's own age: purging by mtime would throw out every old file the night
# it was deleted. (The cutover's ownership normalization is a chown: it only makes ctimes
# younger.)
#
# Files that were in the bins under UGOS get 30 days from the cutover: the first run only
# records its date (/var/lib/nas-recycle-cleanup/epoch) and purges nothing for 30 days, after
# that the ctime alone decides.
#
# Scope: the bin of every share samba.nix gives vfs_recycle, derived from its settings (for
# personal_folder's %H: every home under /home). Per bin, never the bin itself, never across a
# filesystem boundary (-xdev: nested subvolumes, mounts):
#   1. regular files and symlinks with ctime > 30 days (a symlink itself: find never follows
#      one), then
#   2. empty directories nobody changed for an hour. vfs_recycle creates a missing directory
#      and moves the file into it right after; removing it in between would make Samba purge
#      that file. A directory step 1 just emptied therefore goes on the next run. Never an
#      empty nested subvolume (inode 256 on btrfs), which rmdir would delete.
# The unit can only write to the bins and its state directory (ProtectSystem=strict, and no
# CAP_SYS_ADMIN to remount that away), runs only while their pools are mounted and never mounts
# one (Requisite+After, see storage.nix), at idle priority. Per bin it logs what it purged and
# kept: `journalctl -u nas-recycle-cleanup`. tests/base.nix runs it with the VM clock 40 days
# back and forward again, so ctimes really age.
{
  config,
  lib,
  pkgs,
  utils,
  ...
}:
let
  days = 30;
  notify = config.nas.notify;

  # The shares with vfs_recycle, and their bins (recycle:repository is relative to the share).
  recycleShares = lib.filterAttrs (
    name: share: name != "global" && lib.elem "recycle" (lib.toList (share."vfs objects" or [ ]))
  ) config.services.samba.settings;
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

  cleanup = pkgs.writeShellApplication {
    name = "nas-recycle-cleanup";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.findutils
      pkgs.gawk
    ];
    text = ''
      days=${toString days}
      epoch=''${STATE_DIRECTORY:?run it as nas-recycle-cleanup.service}/epoch
      [ -e "$epoch" ] || touch "$epoch"
      now=$(date +%s)
      first=$(stat -c %Y "$epoch")
      if (( (now - first) / 86400 <= days )); then
        echo "grace period since the first run on $(date -d "@$first" +%F):" \
          "nothing is purged before $(date -d "@$((first + (days + 1) * 86400))" +%F)"
        exit 0
      fi

      rc=0
      for bin in ${lib.escapeShellArgs bins}; do
        if [ ! -e "$bin" ] && [ ! -L "$bin" ]; then
          echo "$bin: none"
          continue
        fi
        # A bin that is a symlink, or reached through one, is not a bin: leave it alone.
        if [ -L "$bin" ] || [ ! -d "$bin" ] || [ "$(realpath -e -- "$bin")" != "$bin" ]; then
          echo "$bin: not a plain directory, left alone" >&2
          rc=1
          continue
        fi
        files=$(find "$bin" -xdev -mindepth 1 \( -type f -o -type l \) \
            \( -ctime +"$days" -delete -printf 'purged %s\n' -o -printf 'kept %s\n' \) \
          | awk '{ n[$1]++; b[$1] += $2 }
              END { printf "%d files purged (%.1f MiB), %d kept (%.1f MiB)",
                    n["purged"], b["purged"] / 2^20, n["kept"], b["kept"] / 2^20 }') || rc=1
        dirs=$(find "$bin" -xdev -mindepth 1 -type d -empty -cmin +60 ! -inum 256 \
          -delete -printf x | wc -c) || rc=1
        echo "$bin: $files, $dirs empty directories removed"
      done
      exit "$rc"
    '';
  };
in
{
  imports = [ ./notify.nix ];

  config = lib.mkIf (bins != [ ]) {
    systemd.services.nas-recycle-cleanup = {
      description = "Purge #recycle files deleted more than ${toString days} days ago";
      requisite = poolMounts;
      after = poolMounts;
      onFailure = [ notify.onFailure ];
      # Second guard: a "pool" that is only a directory on the root disk.
      unitConfig.AssertPathIsMountPoint = pools;
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe cleanup;
        StateDirectory = "nas-recycle-cleanup";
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

    assertions =
      lib.mapAttrsToList (name: share: {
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
