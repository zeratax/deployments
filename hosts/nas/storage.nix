# Data pools, as UGOS left them (README.md §Storage stack), plus one move:
#   4× HDD p2 → md1 RAID5 → LVM → btrfs "pool1" → /volume1 (+ /home = subvol @home)
#   SN850X p2 → md2 RAID1 (1 leg) → LVM → btrfs "pool2" → /volume2
#                (+ /home/jonaa = subvol @home/jonaa, mounted inside pool1's /home)
#   USB p1 → btrfs "tier1-backup" → /mnt/tier1-backup
# Nothing here creates, formats or reshapes anything; it assembles and mounts what is
# there. The only writes are share-root modes, snapshots, scrub repairs and the one-time
# ownership normalization, all through mounted filesystems.
#
# Until the UGACL incompat bit is cleared by hand (phase 4) the stock kernel refuses to
# mount pool1/pool2. A failed pool mount therefore never blocks boot, and everything that
# touches a pool runs only if it is mounted (Requisite=), so the box still boots to SSH.
# To (re)mount the pools by hand: `systemctl start nas-pools.target`.
#
# tests/base.nix re-adds `config.fileSystems` below to the VM (qemu-vm overrides it), so
# keep that attribute plain data that does not depend on `config`.
{
  config,
  lib,
  pkgs,
  utils,
  ...
}:
let
  cfg = config.nas.storage;
  notify = config.nas.notify;

  pool1 = "/dev/disk/by-uuid/61f5bbb2-4833-496b-875c-7758e10f8910";
  pool2 = "/dev/disk/by-uuid/b5b06d4e-7faf-427e-a517-2646c340ce1a";

  # The pools are wanted by nas-pools.target, not by local-fs.target (the fstab default,
  # which `nofail` only softens). Every service start pulls sysinit.target and with it
  # local-fs.target's wants; a Requisite= on a mount that is in there merges into that
  # start job, so any refused start would mount the pool after all (seen in the VM test).
  # Like nofail, a failing mount does not hold up boot (the generator warns if both are set).
  poolMount = "x-systemd.wanted-by=nas-pools.target";
  pool1Options = [
    "noatime" # reads must not turn into metadata writes that wake the HDD array
    poolMount
    # md starts RAID5 once all four members are there; a degraded start waits for the 30 s
    # mdadm-last-resort timer. HDD spin-up plus that fits easily. Cost: if the array does
    # not assemble at all, multi-user.target is reached only after this (it waits for
    # nas-pools.target); SSH and networking are not held up.
    "x-systemd.device-timeout=5min"
    # ~31 TiB without block-group-tree: mount reads every block group item off the HDDs,
    # which can outlast systemd's default 90 s and get the mount killed halfway.
    "x-systemd.mount-timeout=10min"
  ];
  pool2Options = [
    "noatime"
    poolMount
    "x-systemd.device-timeout=2min"
  ];

  mountUnit = mountPoint: "${utils.escapeSystemdPath mountPoint}.mount";
  # Run only while these are mounted, and never mount them: RequiresMountsFor= would start
  # the mount itself, so a timer or a restart could remount a pool that an admin took down
  # on purpose (say for an hours-long `btrfs check`). Requisite= just refuses to start.
  onlyIfMounted = mountPoints: {
    requisite = map mountUnit mountPoints;
    after = map mountUnit mountPoints;
  };

  # mdadm --monitor (mdmonitor.service, pulled in by udev for every RAID array) calls this
  # as `<event> <md device> [<member device | mismatch count>]` and waits for it.
  mdadmEvent = pkgs.writeShellScript "mdadm-event" ''
    event=$1 array=$2 detail=''${3:-}
    case $event in
      Fail | FailSpare | DegradedArray | SparesMissing) prio=crit ;;
      Rebuild* | SpareActive | MoveSpare | NewArray | TestMessage) prio=notice ;;
      *) prio=warning ;;
    esac
    msg="$event on $array''${detail:+: $detail}"
    ${pkgs.util-linux}/bin/logger --tag mdadm-event --priority "daemon.$prio" -- "$msg"
    case $event in
      # RebuildFinished also ends every md check, with the mismatch count as detail.
      Fail | DegradedArray | SparesMissing | RebuildFinished)
        ${notify.command} "NAS RAID: $event" "$msg" ;;
    esac
    exit 0
  '';

  # mdadm's own check script (misc/mdcheck). nixpkgs ships the mdcheck_* units but not the
  # script they call (/usr/share/mdadm/mdcheck), so package it from the same source.
  mdcheck =
    pkgs.runCommand "mdcheck"
      {
        nativeBuildInputs = [ pkgs.makeWrapper ];
        buildInputs = [ pkgs.bash ];
      }
      ''
        install -Dm755 ${pkgs.mdadm.src}/misc/mdcheck $out/bin/mdcheck
        substituteInPlace $out/bin/mdcheck --replace-fail 'BINDIR/mdadm' '${pkgs.mdadm}/sbin/mdadm'
        patchShebangs --host $out/bin/mdcheck
        wrapProgram $out/bin/mdcheck --prefix PATH : ${
          lib.makeBinPath [
            pkgs.coreutils
            pkgs.findutils
            pkgs.gnugrep
            pkgs.util-linux
          ]
        }
      '';

  # After the flag clear the share roots are `d--------- root:root` (access used to come
  # from the system.ugacl_self xattr). `z` only adjusts paths that exist and never
  # recurses, so the rules are harmless on an unmounted pool and never walk the 38 TB.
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
  # The Media libraries themselves are jonaa:admin but mode 000 on disk (UGACL granted access;
  # OWNERSHIP.md, "Not fixable by chown"), so the arr stack (uid 1000, Media is its /data) and
  # SMB (forced jonaa:admin) could not enter them. Photos too: the Immich containers run as root and do
  # not care, and 0770 keeps it browsable over SMB like the rest. Same `z` treatment as the share
  # roots: non-recursive, only paths that exist, applied whenever /volume1 is mounted.
  # Exception: with the native Immich (immich.nix, services.immich.enable) the Photos root belongs
  # to immich:admin 0750 (IMMICH-CUTOVER.md); a `z` here would reset it to jonaa:admin 0770 at every
  # mount and lock immich out. Importing immich.nix is what drops it, so the two land together.
  mediaLibraries = map (l: "/volume1/Media/${l}") (lib.filter (l: !(l == "Photos" && config.services.immich.enable)) [
    "Anime"
    "Books"
    "Filme"
    "Movies"
    "Music"
    "Photos"
    "Sendungen"
    "Shows"
    "unsorted"
  ]);
  rootMode = mode: user: group: { z = { inherit mode user group; }; };
  rootsSettings =
    lib.genAttrs shareRoots (_: rootMode "0770" "jonaa" "admin")
    // lib.genAttrs mediaLibraries (_: rootMode "0770" "jonaa" "admin")
    // {
      # Same treatment for the homes: createHome is off (users.nix), so nothing else ever
      # fixes them. Modes as measured on UGOS. (Paperless/consume: no rule, see below.)
      "/home/jonaa" = rootMode "0700" "jonaa" "admin";
      "/home/ingo" = rootMode "0770" "ingo" "admin";
    };
  # The same rules as one file, for the installer (system.build.nasCutover below): the module
  # renders systemd.tmpfiles.settings into a package of its own that nothing can refer to.
  rootsRulesFile = pkgs.writeText "${rootsRules}.conf" (
    lib.concatStrings (
      lib.mapAttrsToList (path: t: "z ${path} ${t.z.mode} ${t.z.user} ${t.z.group} -\n") rootsSettings
    )
  );
  tmpfiles = "${config.systemd.package}/bin/systemd-tmpfiles";

  # Paperless/consume gets no rule: Paperless runs as root inside its container
  # (USERMAP_UID=0) and chowns consume to 0:0 at every start, and a rule into that root-owned
  # directory below a jonaa-owned share root trips tmpfiles' unsafe-path-transition check. The
  # scanner and SMB (forced to jonaa:admin) write there through a POSIX ACL (g:admin:rwx, the
  # default ACL too) that the installer's step 04 sets once; the chown leaves it alone.

  # systemd-tmpfiles-setup runs once at boot and does not wait for the pools, and the
  # first mount after the flag clear happens by hand. So re-apply the rules each time one
  # of the filesystems is mounted.
  # Pulled in by the mount, so it must not require the mount back (not even Requisite=):
  # the two jobs would reference each other and outlive systemd's transaction GC, so any
  # transaction that merely touches the mount would start it. Ordering plus a condition.
  rootsMounts = [
    "/volume1"
    "/volume2"
    "/home"
    "/home/jonaa" # the NVMe subvolume, mounted inside /home
  ];
  rootsService =
    mountPoint:
    let
      # /home/jonaa is a mount of its own inside /home, but its rule also sits under the prefix
      # /home, which nas-roots-home applies whenever /home is mounted, with /home/jonaa or not.
      # Without the NVMe, /home/jonaa is the empty directory on pool1 that is only its mount
      # point, root:root 000 so that nothing can write into the HDD there; `z` would chown it to
      # jonaa 0700 and defeat that. So each unit leaves out the other listed mount points below
      # its own (--exclude-prefix): those rules run only when their own mount is there.
      nested = lib.filter (m: lib.hasPrefix "${mountPoint}/" m) rootsMounts;
    in
    lib.nameValuePair "nas-roots-${utils.escapeSystemdPath mountPoint}" {
      description = "Owner and mode of the share/home roots on ${mountPoint}";
      wantedBy = [ (mountUnit mountPoint) ];
      after = [ (mountUnit mountPoint) ];
      unitConfig.ConditionPathIsMountPoint = mountPoint;
      # A pool that is not there is nas-pools-check's to report (the condition skips the unit);
      # a failing rule is a push.
      onFailure = [ notify.onFailure ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.concatStringsSep " " (
          [
            "${tmpfiles} --create --prefix=${mountPoint}"
          ]
          ++ map (m: "--exclude-prefix=${m}") nested
          ++ [ "/etc/tmpfiles.d/${rootsRules}.conf" ]
        );
      };
    };

  # snapshot_dir must exist; created by the service itself so that it can only ever
  # happen on the mounted pool, never under an empty mount point.
  btrbkOn =
    mountPoint:
    onlyIfMounted [ mountPoint ]
    // {
      onFailure = [ notify.onFailure ];
      serviceConfig.ExecStartPre = [
        "+${pkgs.coreutils}/bin/install -d -m 0750 -o root -g admin ${mountPoint}/@btrbk"
      ];
    };

  btrfs = lib.getExe pkgs.btrfs-progs;

  normalize = cfg.normalizeOwnership;

  # The cutover's one-time hand-over of root:root files, as a script of its own: the unit below
  # runs it, and so does the installer's step 04 (../installer), with the pools mounted at the
  # same paths. One traversal per tree decides what changes, and its record is on disk before
  # anything changes. -xdev keeps it inside that subvolume (btrfs gives each its own st_dev),
  # so nested subvolumes and snapshots are never entered. chown -h: never through a symlink. A
  # tree with a record keeps it: a second run cannot overwrite the way back, it only applies the
  # record again (idempotent: --from=0:0), which finishes a run that was cut short. The records
  # live on pool2 outside /volume2/tmp (jonaa's TMPDIR, aged out after 10 days), root-only.
  recordsDir = "/volume2/nixos-migration";
  normalizeScript = pkgs.writeShellScript "nas-normalize-ownership" ''
    set -e -o pipefail
    export PATH=${
      lib.makeBinPath [
        pkgs.coreutils
        pkgs.findutils
      ]
    }
    records=${recordsDir}
    install -d -m 0700 "$records"
    chown 0:0 "$records" && chmod 0700 "$records"
    prune=(-false)
    for e in ${lib.escapeShellArgs normalize.exclude}; do prune+=(-o -path "$e"); done
    trees=(${lib.escapeShellArgs (map (p: p.path) normalize.paths)})
    owners=(${lib.escapeShellArgs (map (p: "${toString p.owner}:${toString p.group}") normalize.paths)})
    for i in "''${!trees[@]}"; do
      tree=''${trees[$i]} owner=''${owners[$i]}
      if [ ! -d "$tree" ]; then echo "skip $tree: no such directory"; continue; fi
      record=$records/ownership-before-$(printf '%s' "$tree" | sha256sum | cut -c1-16)
      if [ -e "$record.txt" ]; then
        xargs -0 -r chown --no-dereference --from=0:0 "$owner" < "$record.paths0"
        echo "skip $tree: already done ($record.txt), its record applied again"
        continue
      fi
      find "$tree" -xdev \( "''${prune[@]}" \) -prune -o -uid 0 -gid 0 \
        -fprint0 "$record.paths0.tmp" -fprintf "$record.list.tmp" '%m %p\n'
      {
        echo "# $tree: root:root before nas-normalize-ownership, $(date -Is). Mode, path:"
        echo "# revert: xargs -0 -r chown --no-dereference 0:0 < $record.paths0"
        cat "$record.list.tmp"
      } > "$record.txt.tmp"
      sync "$record.paths0.tmp" "$record.txt.tmp"
      mv "$record.paths0.tmp" "$record.paths0"
      mv "$record.txt.tmp" "$record.txt"
      rm "$record.list.tmp"
      sync -f "$records" # the renames too, before the first chown
      xargs -0 -r chown --no-dereference --from=0:0 "$owner" < "$record.paths0"
      echo "$tree: $(tr -cd '\0' < "$record.paths0" | wc -c) entries now $owner, record $record.txt"
    done
  '';
  # Container data and UGOS internals (snapshots, @docker, ...): root-owned files there
  # belong to root processes.
  normalizeForbidden = [
    "/volume2/docker"
    "/volume1/@"
    "/volume2/@"
  ];
  under = dir: path: path == dir || lib.hasPrefix "${dir}/" path;
in
{
  imports = [ ./notify.nix ];

  options.nas.storage.normalizeOwnership = {
    paths = lib.mkOption {
      type = lib.types.listOf (
        lib.types.coercedTo lib.types.str (path: { inherit path; }) (
          lib.types.submodule {
            options = {
              path = lib.mkOption {
                type = lib.types.str;
                description = "The tree.";
              };
              owner = lib.mkOption {
                type = lib.types.ints.unsigned;
                default = 1000;
                description = "uid its root:root entries get (default jonaa).";
              };
              group = lib.mkOption {
                type = lib.types.ints.unsigned;
                default = 10;
                description = "gid they get (default admin).";
              };
            };
          }
        )
      );
      default = [ ];
      # The cutover list's shape. A home goes to its own user: personal_folder's recycle guard
      # (samba.nix) wants the bin owned by whoever connects, and ingo's #recycle is root:root
      # 0777 on UGOS today.
      example = lib.literalExpression ''
        [
          "/home/jonaa"
          "/volume1/Archive/#recycle"
          { path = "/home/ingo"; owner = 1001; group = 100; } # ingo:users
        ]
      '';
      description = ''
        Trees whose root:root entries are handed to their owner (a plain path: jonaa:admin,
        1000:10) once, at the cutover. UGOS's Samba wrote as uid 0 for @admin (`admin users`),
        so e.g. ~/projects, the #recycle trees and parts of the shares are root-owned, which
        jonaa (and Samba's force user) can no longer write. Fill from the dry-run inventory.
        Started by hand from the runbook (`systemctl start nas-normalize-ownership`), never
        automatically; with an empty list the unit does not exist.
      '';
    };
    exclude = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "/volume1/Paperless/media"
        "/volume1/Paperless/export"
        "/volume1/Media/Photos"
      ];
      description = "App-managed trees (root containers in step A) that keep their owners.";
    };
  };

  config = {
    boot.swraid = {
      enable = true;
      # Both arrays carry the same superblock name (NAS:UGREEN-DATA-x86_64-53AA08), so they
      # are identified by UUID only. An ARRAY match makes mdadm treat the array as local
      # whatever its recorded homehost ("NAS" vs the hostname "nas"), so no HOMEHOST line is
      # needed. AUTO -all: assemble only these two, never a stray array from another disk.
      mdadmConf = ''
        AUTO -all
        ARRAY /dev/md1 UUID=164583b8:e16c884d:005d2c82:91bbdc04
        ARRAY /dev/md2 UUID=fb3d12fc:aa3e0f6b:8b45542f:e2c01069
        PROGRAM ${mdadmEvent}
      '';
    };
    # Keep the data arrays out of stage 1. swraid copies mdadm.conf and the md udev rules
    # into the initrd, where md1 would assemble incrementally. With a member missing, the
    # 30 s mdadm-last-resort timer started there dies at switch-root, and stage 2 can no
    # longer take the members: `mdadm -I` can't reopen them O_EXCL while the inactive array
    # holds them, so it never re-arms the timer and md1 would stay down. An initrd config
    # that assembles nothing leaves all of it, timer included, to stage 2.
    boot.initrd.systemd.contents."/etc/mdadm.conf".text = lib.mkForce "AUTO -all\n";
    # ... but the md driver must be there for stage 2's udev coldplug: nothing else loads
    # md_mod once the initrd stops assembling (`mdadm -I` does not), and loading it from
    # stage 2's modules-load would race the coldplug. Modules survive the switch-root.
    boot.initrd.kernelModules = [
      "md_mod"
      "raid1"
      "raid456"
    ];
    # LVM: NixOS defaults (event activation via udev, no thin/cache). The VGs have no system
    # ID and UGOS used no devices file, so they activate as they are.

    fileSystems = {
      "/volume1" = {
        device = pool1;
        fsType = "btrfs";
        options = [ "subvolid=5" ] ++ pool1Options;
      };
      # The homes' parent: ingo's home (@home/ingo) stays a subvolume of it on the HDDs.
      "/home" = {
        device = pool1;
        fsType = "btrfs";
        options = [ "subvol=@home" ] ++ pool1Options;
      };
      "/volume2" = {
        device = pool2;
        fsType = "btrfs";
        # No ssd/discard=async: the kernel picks both itself on non-rotational devices that
        # support discard (md and dm pass both through), same as UGOS had them.
        options = [ "subvolid=5" ] ++ pool2Options;
      };
      # jonaa's home is an NVMe subvolume (@home/jonaa, under the plain directory /volume2/@home),
      # mounted inside pool1's /home over the empty directory @home/jonaa there. No ordering is
      # declared here: systemd makes every mount require and follow the mounts of its parent
      # directories by itself, so home-jonaa.mount waits for home.mount, and without /home it
      # cannot mount at all. Without the NVMe, /home/jonaa stays that directory, root:root 000
      # (see rootsService), so nothing can write into the HDD there.
      "/home/jonaa" = {
        device = pool2;
        fsType = "btrfs";
        options = [ "subvol=@home/jonaa" ] ++ pool2Options;
      };
      # The restic tier-1 USB disk; may be absent. The backup units are only ordered after it,
      # and backup.sh finds it by label/findmnt and mounts it itself if it is not mounted, so it
      # stays a plain nofail mount.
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
    # ugreen-btrfstune is not installed: phase 4 runs it from the installer/dry-run image,
    # which carry pkgs.ugreen-btrfs-progs.

    systemd.tmpfiles.settings.${rootsRules} = rootsSettings;

    systemd.services =
      lib.listToAttrs (map rootsService rootsMounts)
      // {
        btrbk-pool1 = btrbkOn "/volume1";
        btrbk-pool2 = btrbkOn "/volume2";
        btrbk-home = btrbkOn "/volume2";

        # UGOS's unit name (home-briefing watches it). Both scrubs in the foreground (-B),
        # one after the other, so the unit's result is the scrubs' result.
        btrfs-scrub =
          onlyIfMounted [
            "/volume1"
            "/volume2"
          ]
          // {
            description = "Monthly btrfs scrub of /volume1 and /volume2";
            restartIfChanged = false; # a switch must never kill a multi-day scrub
            onFailure = [ notify.onFailure ];
            script = ''
              rc=0
              for fs in /volume1 /volume2; do
                echo "scrubbing $fs"
                ${btrfs} scrub start -B "$fs" || rc=$?
              done
              exit "$rc"
            '';
            serviceConfig = {
              Type = "oneshot";
              Nice = 19;
              CPUSchedulingPolicy = "idle";
              IOSchedulingClass = "idle";
              # A stop (shutdown, systemctl stop) interrupts the scrub, it does not fail it: no
              # push for that. The next monthly run starts over.
              SuccessExitStatus = "SIGTERM";
              # Stopped (shutdown, systemctl stop): the kernel scrub must not keep running.
              ExecStopPost = [
                "-${btrfs} scrub cancel /volume1"
                "-${btrfs} scrub cancel /volume2"
              ];
            };
          };

        # md parity check (btrfs scrub never reads RAID5 parity), quarterly on the 15th, two
        # weeks off the scrub: start re-arms and checks for 6 h, continue resumes nightly.
        # Mismatches arrive via mdadm's RebuildFinished event (mdadmEvent above).
        mdcheck_start = {
          onFailure = [ notify.onFailure ];
          serviceConfig = {
            Type = "oneshot";
            ExecStart = [
              ""
              "${mdcheck}/bin/mdcheck --restart"
              "${mdcheck}/bin/mdcheck --start --duration '6 hours'"
            ];
            # mdcheck exits 129 from its SIGTERM trap after saving its position: a stopped
            # check (shutdown) is paused, not failed.
            SuccessExitStatus = "129";
          };
        };
        mdcheck_continue = {
          onFailure = [ notify.onFailure ];
          serviceConfig = {
            Type = "oneshot";
            # --continue, not upstream's --start: checks begin on the 15th only, not on the
            # first night after the install.
            ExecStart = [
              ""
              "${mdcheck}/bin/mdcheck --continue --duration '6 hours'"
            ];
            SuccessExitStatus = "129";
          };
        };

        # Covers what no unit failure reports: an array that never shows up, or a pool that
        # does not mount (UGACL, missing device). Ordering only: it waits for the boot-time
        # mount attempts and mounts nothing itself.
        nas-pools-check = {
          description = "Report pools that are not mounted after boot";
          wantedBy = [ "multi-user.target" ];
          after = map mountUnit [
            "/volume1"
            "/home"
            "/home/jonaa"
            "/volume2"
          ];
          path = [ pkgs.util-linux ];
          script = ''
            missing=""
            for mp in /volume1 /home /home/jonaa /volume2; do
              mountpoint -q "$mp" || missing="$missing $mp"
            done
            if [ -n "$missing" ]; then
              ${notify.command} "NAS: pool not mounted" \
                "Not mounted after boot:$missing. See journalctl -b -u volume1.mount -u volume2.mount -u home-jonaa.mount."
            fi
          '';
          serviceConfig.Type = "oneshot";
        };
      }
      // lib.optionalAttrs (normalize.paths != [ ]) {
        nas-normalize-ownership =
          onlyIfMounted [
            "/volume1"
            "/volume2"
            "/home"
          ]
          // {
            description = "Cutover: hand UGOS's root:root files to their owners (listed trees)";
            restartIfChanged = false; # never re-run by a switch; the runbook starts it once
            onFailure = [ notify.onFailure ];
            serviceConfig = {
              Type = "oneshot";
              # Not on the live system once the cutover has run it (the installer's 04 calls the
              # script directly): by then root containers have recreated root-owned files at
              # recorded paths, and a re-run would hand those to jonaa too.
              ExecStartPre = pkgs.writeShellScript "nas-normalize-ownership-guard" ''
                if [ -e ${recordsDir}/cutover/04-done ]; then
                  echo "refused: the cutover normalized these trees already (${recordsDir}/cutover/04-done); do not run this on the live system (OWNERSHIP.md)" >&2
                  exit 1
                fi
              '';
              ExecStart = normalizeScript; # see its definition; the installer runs it too
            };
          };
      };

    # What the installer's step 04 runs on the freshly cleared pools (../installer), so the
    # first NixOS boot finds them exactly as the units below would leave them: the same tmpfiles
    # rules as nas-roots-* (share roots, homes, Media libraries) and the same normalization script
    # with the same list (null while the list is empty). `roots`: the share roots and libraries
    # those rules make 0770 jonaa:admin (the first-boot helper checks them).
    system.build.nasCutover = {
      rootsRules = rootsRulesFile;
      roots = shareRoots ++ mediaLibraries;
      inherit recordsDir;
      normalizeOwnership = if normalize.paths == [ ] then null else normalizeScript;
    };

    # Mounts the pools at boot (via multi-user.target) and by hand; see poolMount.
    systemd.targets.nas-pools = {
      description = "NAS data pools";
      wantedBy = [ "multi-user.target" ];
    };

    systemd.timers = {
      btrfs-scrub = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnCalendar = "*-*-01 04:00:00";
          Persistent = true;
          RandomizedDelaySec = "1h";
        };
      };
      mdcheck_start = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnCalendar = [
            ""
            "*-01,04,07,10-15 01:00:00"
          ];
          Persistent = true;
        };
      };
      mdcheck_continue = {
        wantedBy = [ "timers.target" ];
        timerConfig.OnCalendar = [
          ""
          "*-*-* 01:05:00" # after mdcheck_start, which skips arrays that are still checking
        ];
      };
    };

    # btrbk's account owns only /var/lib/btrbk. Pinned: the dynamic default (999 downwards)
    # is an id that container data on /volume2/docker uses (see users.nix).
    users.users.btrbk.uid = 990;
    users.groups.btrbk.gid = 990;

    # Snapshots, replacing UGOS's schedule (daily, keep 30). UGOS's own `@snapshot` tree is
    # left alone. Media is not snapshotted (re-downloadable, and its churn would pin space).
    # jonaa's home is on pool2 (below); ingo's stays on pool1.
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
            "@home/ingo".snapshot_name = "home-ingo";
          };
        };
      };
      # pool2 is mostly plain directories (/volume2/docker is not a subvolume), so snapshot
      # its top level. That does not descend into nested subvolumes, hence Unsorted and jonaa's home
      # (the NVMe subvolume at /home/jonaa, instance `home` below) on their own.
      pool2.settings = {
        snapshot_preserve_min = "latest";
        snapshot_preserve = "14d";
        snapshot_dir = "/volume2/@btrbk";
        subvolume = {
          "/volume2".snapshot_name = "pool2";
          "/volume2/Unsorted".snapshot_name = "Unsorted";
        };
      };
      # jonaa's home hourly, because the atlas vault in it is written by Pi Roam's agents too
      # (pi-roam-vault.nix) and syncs to every device: hourly ones kept 48 h, daily ones 30 days,
      # like the pool1 homes. Same names and directory as before, so the daily snapshots carry on.
      home = {
        onCalendar = "hourly";
        settings = {
          snapshot_preserve_min = "latest";
          snapshot_preserve = "48h 30d";
          snapshot_dir = "/volume2/@btrbk";
          subvolume."/volume2/@home/jonaa".snapshot_name = "home-jonaa";
        };
      };
    };

    # qgroups: UGOS left quotas enabled but inconsistent on BOTH pools. Never run
    # `btrfs quota rescan` on them (hours of HDD reads, and nothing here uses the numbers).
    # Plan: try `btrfs quota disable` on the dry-run overlay, decide in phase 4. Nothing in
    # this config touches quotas.

    assertions = map (
      { path, ... }:
      {
        assertion =
          lib.any (pool: lib.hasPrefix pool path) [
            "/volume1/"
            "/volume2/"
            "/home/"
          ]
          && !lib.any (f: lib.hasPrefix f path) normalizeForbidden
          && !lib.any (e: under e path) normalize.exclude;
        message = "nas.storage.normalizeOwnership.paths: ${path} must be below /volume1, /volume2 or /home and outside ${
          toString (normalizeForbidden ++ normalize.exclude)
        }.";
      }
    ) normalize.paths;
  };
}
