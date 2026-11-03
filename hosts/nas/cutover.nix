# The cutover's footprint in the NAS config (installer RUNBOOK, ./installer):
#  - the ownership normalization list (OWNERSHIP.md): the installer's step 04 runs storage.nix's
#    nas-normalize-ownership logic with it, before the first boot;
#  - first boot: the one-time import of UGOS's smbpasswd the installer staged;
#  - `nas-cutover-first-boot`, the operator's first-boot helper (docker clean-up and start, the
#    verification, and once all of it passes, the rescue installer no longer preferred at boot);
#    see ./cutover-first-boot.sh. Nothing here runs at every boot: boot-complete.target (and with
#    it base.nix's health gate) stays pulled in only by boot counting.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.nas.cutover;
  notify = config.nas.notify;

  # The UGOS hashes the installer copied from its RAM to the new root (step 05). Imported once,
  # then renamed, so the unit's condition is false from then on.
  staged = "/var/lib/nas-cutover/smbpasswd";

  # Shares the helper lists over SMB: every pool share as jonaa, personal_folder per home user.
  shares =
    lib.attrNames (
      lib.filterAttrs (
        _: s:
        s ? path
        && lib.any (p: lib.hasPrefix p s.path) [
          "/volume1/"
          "/volume2/"
        ]
      ) (removeAttrs config.services.samba.settings [ "global" ])
    )
    ++ [
      "personal_folder:jonaa"
      "personal_folder:ingo"
    ];

  facts = {
    NAS_POOL1_UUID = "61f5bbb2-4833-496b-875c-7758e10f8910";
    NAS_POOL2_UUID = "b5b06d4e-7faf-427e-a517-2646c340ce1a";
    NAS_DOCKER_ROOT = config.virtualisation.docker.daemon.settings.data-root;
    NAS_TREE_DIR = cfg.treeDir;
    # Root's, outside /volume2/tmp: the records and state of the cutover, and the tree 05 kept.
    NAS_RECORDS_DIR = config.system.build.nasCutover.recordsDir;
    NAS_RESCUE_ENTRY = cfg.rescueEntry;
    NAS_ESP = config.boot.loader.efi.efiSysMountPoint;
    NAS_IPV6_SUFFIX = lib.removePrefix "static:" config.systemd.network.networks."10-lan0".ipv6AcceptRAConfig.Token;
    # SMB writes there through the ACL the installer's 04 set (storage.nix).
    NAS_CONSUME_DIR = "/volume1/Paperless/consume";
  };
  arrays = {
    NAS_MANUAL_STACKS = cfg.manualStacks;
    NAS_DROPPED = cfg.droppedContainers;
    NAS_SHARES = shares;
    NAS_USER_UNITS = cfg.userUnits;
    NAS_TIMERS = cfg.timers;
    # Share roots and Media libraries: tmpfiles makes them 0770 jonaa:admin (storage.nix).
    NAS_ROOTS = config.system.build.nasCutover.roots;
  };

  firstBoot = pkgs.writeShellApplication {
    name = "nas-cutover-first-boot";
    runtimeInputs = with pkgs; [
      coreutils
      findutils
      gnugrep
      gnused
      gawk
      jq
      iproute2
      util-linux
      btrfs-progs
      e2fsprogs # chattr: efivarfs keeps systemd-boot's variables immutable
      acl # getfacl
      samba # pdbedit, smbclient
      nut # upsc
      config.virtualisation.docker.package
      config.systemd.package
    ];
    text =
      lib.concatLines (lib.mapAttrsToList (k: v: "${k}=${lib.escapeShellArg v}") facts)
      + lib.concatLines (
        lib.mapAttrsToList (k: v: "${k}=(${lib.concatMapStringsSep " " lib.escapeShellArg v})") arrays
      )
      + "NAS_NOTIFY=${lib.escapeShellArg notify.command}\n"
      + builtins.readFile ./cutover-first-boot.sh;
  };
in
{
  imports = [ ./notify.nix ];

  options.nas.cutover = {
    manualStacks = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Compose stacks Jona starts himself: the helper lists them and never starts their containers (dockerd may, by their restart policy, as on UGOS).";
    };
    droppedContainers = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Containers dropped with the migration (README § Decisions); the helper `docker rm -f`s them.";
    };
    userUnits = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "jonaa's user units the helper expects active after the first boot.";
    };
    timers = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "System timers the helper expects scheduled.";
    };
    treeDir = lib.mkOption {
      type = lib.types.str;
      default = "/volume2/tmp/nixos-migration/installer";
      description = "Where the installer tree is copied to on pool2 (jonaa's /volume2/tmp) and launched from; the launcher writes UGOS's pre-kexec docker picture next to itself. Step 05 moves the tree to the records directory.";
    };
    rescueEntry = lib.mkOption {
      type = lib.types.str;
      default = "nas-installer-rescue.conf";
      description = "The loader entry of the rescue installer that step 05 puts on the ESP.";
    };
  };

  config = {
    # ── Ownership normalization (OWNERSHIP.md, decided 2026-11-02) ─────────────────────────────
    # Run once, by the installer's step 04, with storage.nix's logic: root:root entries below these
    # trees go to jonaa:admin (ingo's bin to ingo:users), each tree's before-list goes to root's
    # /volume2/nixos-migration first. The excludes stay storage.nix's defaults (Paperless media and
    # export, Media/Photos: root containers). Never Media as a whole: 99.85 % of its root-owned
    # entries are Jellyfin sidecars that the root Jellyfin container keeps recreating.
    nas.storage.normalizeOwnership.paths = [
      # nas-smb-guard refuses a share whose #recycle is not the effective user's (samba.nix)
      "/volume1/Archive/#recycle"
      "/volume1/Paperless/#recycle"
      "/volume1/Resources/#recycle"
      "/volume1/Projects/#recycle"
      "/volume1/Games/#recycle"
      "/home/jonaa/#recycle"
      {
        path = "/home/ingo/#recycle";
        owner = 1001;
        group = 100; # ingo:users
      }
      # jonaa's data, root-owned because UGOS's Samba wrote as uid 0 for @admin
      "/home/jonaa/projects"
      "/home/jonaa/documents"
      "/home/jonaa/.config"
      "/home/jonaa/scripts"
      "/home/jonaa/firefly"
      "/volume2/Unsorted"
      # 26 root-owned series directories block Sonarr imports here
      "/volume1/Media/Anime"
    ];

    # ── Docker after the first boot (README § Containers) ─────────────────────────────────────
    nas.cutover = {
      manualStacks = [
        "/home/jonaa/firefly"
        "/home/jonaa/projects/agent-bridge"
      ];
      droppedContainers = [
        "firefox-app-1"
        "wyoming-whisper"
        "wyoming-canary"
        "kokoro-onnx"
        "wyoming_openai_onnx"
      ];
      userUnits = [
        "archive-browser.target"
        "home-briefing.target"
        "media-encoder.service"
        "atlas-sync.service"
        "a2f-review.service"
      ];
      timers = [
        "restic-backup.timer"
        "restic-offsite.timer"
        "restic-offsite-irreplaceable.timer"
        "btrfs-scrub.timer"
        "btrbk-pool1.timer"
        "btrbk-pool2.timer"
      ];
    };

    environment.systemPackages = [ firstBoot ];

    # ── First boot: UGOS's SMB password hashes, once ────────────────────────────────────────────
    # Before smbd, so the first SMB login already works. The accounts exist as UNIX users with
    # the UGOS uids (users.nix). On success the file is renamed: the condition then keeps this
    # unit from ever running again (nas-cutover-first-boot --finalize deletes the copy).
    systemd.services.nas-cutover-smbpasswd = {
      description = "Cutover: import UGOS's SMB password hashes into Samba's passdb (once)";
      wantedBy = [ "multi-user.target" ];
      before = [ "samba-smbd.service" ];
      unitConfig.ConditionPathExists = staged;
      onFailure = [ notify.onFailure ];
      path = [
        config.services.samba.package
        pkgs.coreutils
        pkgs.gnugrep
      ];
      serviceConfig = {
        Type = "oneshot";
        UMask = "0077";
      };
      script = ''
        set -o pipefail
        install -d -m 0700 /var/lib/samba/private
        pdbedit -s /etc/samba/smb.conf -i smbpasswd:${staged} -e tdbsam
        accounts=$(pdbedit -s /etc/samba/smb.conf -L | cut -d: -f1 | tr '\n' ' ')
        echo "Samba accounts now: $accounts"
        missing=""
        for u in $(grep -v '^#' ${staged} | cut -d: -f1); do
          pdbedit -s /etc/samba/smb.conf -L -u "$u" >/dev/null 2>&1 || missing="$missing $u"
        done
        [ -z "$missing" ] || { echo "not imported:$missing" >&2; exit 1; }
        mv ${staged} ${staged}.imported
      '';
    };
  };
}
