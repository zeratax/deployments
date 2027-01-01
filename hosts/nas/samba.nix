# Samba: the UGOS shares (README.md §Samba, rendered from UGOS's smbglb.conf/smbshare.conf),
# minus the UGOS-only bits (ug_xattr_filter, full_audit, `skip smb perm`, `admin users`).
#
# passdb: tdbsam, not managed declaratively. The UGOS NT hashes are imported once, at the
# first boot after the cutover, from the smbpasswd the installer staged (cutover.nix):
#   pdbedit -i smbpasswd:/path/to/ugos-smbpasswd -e tdbsam
# (the accounts must exist as UNIX users first; users.nix keeps the same names and uids).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  invalidUsers = [
    "root"
    "nobody"
    "homeassistant" # in group admin, so @admin shares would otherwise let it in
  ];

  # Runs as root before every tree connect; non-zero refuses it (root preexec close).
  #   nas-smb-guard <mount point> [<share path> <effective user>]
  # 1. The share's filesystem must be mounted: a client never sees (or writes into) the
  #    empty mount point of a missing pool or an absent USB disk.
  # 2. Recycle shares: <share>/#recycle must belong to the effective user and be writable.
  #    vfs_recycle deletes a file for good when it can't move it into the repository
  #    (vfs_recycle.c: "Could not create directory, purging", "Move error ... purging").
  #    UGOS's Samba wrote as uid 0 for admins, so existing #recycle trees stay root:root
  #    until the cutover normalization (which hands a home's tree to that home's user);
  #    until then the share refuses connections instead of turning every delete into a
  #    permanent one. (Only the top dir is checked, per connect; root-owned dirs further
  #    down are the normalization's job.)
  guard = pkgs.writeShellScript "nas-smb-guard" ''
    mount=$1 share=''${2:-} user=''${3:-}
    refuse() { ${pkgs.util-linux}/bin/logger --tag nas-smb-guard -- "refused $share: $*"; exit 1; }
    ${pkgs.util-linux}/bin/mountpoint -q "$mount" || refuse "$mount is not mounted"
    if [ -n "$share" ] && [ -e "$share/#recycle" ]; then
      read -r owner mode < <(${pkgs.coreutils}/bin/stat -c '%U %a' "$share/#recycle")
      if [ "$owner" != "$user" ] || [ $((8#$mode & 8#200)) -eq 0 ]; then
        refuse "#recycle is $owner $mode, not writable for $user: deletes would be permanent (nas-normalize-ownership)"
      fi
    fi
    exit 0
  '';
  guarded = args: {
    "root preexec" = "${guard} ${args}";
    "root preexec close" = "yes";
  };

  # Same recycle bin as UGOS (deleted files go to <share>/#recycle, keeping the tree), and
  # the guard that keeps it from silently purging. %P = share path; `user` is whoever the
  # files are written as (the force user, or %u where there is none).
  recycle =
    mountPoint: user:
    {
      "vfs objects" = [
        "catia"
        "fruit"
        "streams_xattr"
        "recycle"
      ];
      "recycle:repository" = "#recycle";
      "recycle:keeptree" = "yes";
      "recycle:versions" = "yes";
      "recycle:directory_mode" = "0777";
      "recycle:minsize" = "0";
      "recycle:maxsize" = "0";
      "recycle:exclude_dir" = "#recycle";
    }
    // guarded "${mountPoint} %P ${user}";

  # Group-gated shares. Without UGACL nothing grants access to the share roots any more,
  # so every connection acts as jonaa:admin on disk (UGOS ran these as uid 0 via
  # `admin users`; nas-normalize-ownership hands those root:root files to jonaa:admin).
  # `valid users` is checked against the connecting user, not the forced one, so it still
  # decides who gets in (write list = valid users, as on UGOS).
  gated =
    {
      path,
      mountPoint,
      users,
      comment,
      withRecycle ? false,
      hideUnreadable ? true,
    }:
    {
      inherit path comment;
      browseable = "yes";
      "read only" = "yes"; # write access comes from `write list`
      "valid users" = users;
      "write list" = users;
      "force user" = "jonaa";
      "force group" = "admin";
      "hide unreadable" = if hideUnreadable then "yes" else "no";
    }
    // (if withRecycle then recycle mountPoint "jonaa" else guarded mountPoint);

  mountUnits = map (m: "${m}.mount");

  # Every pool share's guard as a tree connect runs it: %P = the share's path, and
  # personal_folder (%H) once per home, with %u = its user. The installer runs these after its
  # step 04 (and in 06): a share whose guard refuses would be unusable after the first boot.
  # tier1-backup is about the USB disk being mounted, not about the cutover, so it is left out.
  homeUsers = [
    "jonaa"
    "ingo"
  ];
  guardLines = lib.concatLists (
    lib.mapAttrsToList (
      share: s:
      let
        cmd = s."root preexec";
        onPools = lib.any (p: lib.hasPrefix p s.path) [
          "/volume1/"
          "/volume2/"
        ];
      in
      if !(s ? "root preexec") then
        [ ]
      else if s.path == "%H" then
        map (
          u:
          "${share}\t${
            lib.replaceStrings
              [
                "%P"
                "%u"
              ]
              [
                "/home/${u}"
                u
              ]
              cmd
          }"
        ) homeUsers
      else if onPools then
        [ "${share}\t${lib.replaceStrings [ "%P" ] [ s.path ] cmd}" ]
      else
        [ ]
    ) (removeAttrs config.services.samba.settings [ "global" ])
  );
in
{
  system.build.nasSmbGuards = pkgs.writeText "nas-smb-guards" (lib.concatLines guardLines);

  # Only for the archive-kaine share. Its Samba password is set by hand like every other account's
  # (passdb isn't declarative, see the top): `smbpasswd -a kaine-pi`; kaine keeps it root-only.
  users.users.kaine-pi = {
    uid = 1160;
    isSystemUser = true;
    group = "kaine-pi";
    shell = pkgs.shadow; # nologin
    description = "Samba, read-only Archive for kaine";
  };
  users.groups.kaine-pi.gid = 1160;

  services.samba = {
    enable = true;
    # LAN only: the ports are opened on lan0 below, not on every interface (no tailscale,
    # docker bridges or global IPv6 from elsewhere).
    openFirewall = false;
    # Standalone server, local accounts only: winbindd has nothing to do.
    winbindd.enable = false;

    settings = {
      global = {
        workgroup = "WORKGROUP";
        "netbios name" = "NAS";
        "netbios aliases" = "nas"; # as on UGOS
        "server string" = "%h";
        # lan0 is the cabled NIC, renamed by a .link file in network.nix.
        interfaces = [
          "lan0"
          "lo"
        ];
        "bind interfaces only" = "yes";
        "server role" = "standalone server";
        security = "user";
        "passdb backend" = "tdbsam";
        "map to guest" = "never";
        "invalid users" = invalidUsers;

        "server min protocol" = "SMB2_02";
        "ntlm auth" = "ntlmv2-only";
        "server multi channel support" = "no"; # UGOS had it off; enable deliberately later

        # On-disk compatibility with what UGOS wrote: catia maps the Windows-illegal
        # characters to the same private-use code points, fruit/streams_xattr keep macOS
        # metadata and ADS in user.* xattrs.
        "vfs objects" = [
          "catia"
          "fruit"
          "streams_xattr"
        ];
        "catia:mappings" =
          "0x0022:0xf020,0x002a:0xf021,0x003c:0xf023,0x003e:0xf024,0x003f:0xf025,0x005c:0xf026,0x007c:0xf027";
        "fruit:veto_appledouble" = "no";

        # Clients must not rewrite permissions: under force user a Windows "apply to all
        # enclosed items" (NT ACLs) or a Mac (fruit's NFS ACEs) would chmod whole trees.
        "nt acl support" = "no";
        "fruit:nfs_aces" = "no";

        # As on UGOS: new files take the parent's rw bits, new dirs its full mode (Paperless/consume
        # has a default ACL from the installer's 04, see storage.nix). The masks below are UGOS's
        # too; with inherit permissions they no longer decide anything.
        "inherit permissions" = "yes";
        # Without the masks, the DOS archive flag every new file gets would turn into the
        # owner's x bit (UGOS's files came out 0760). DOS flags live in user.DOSATTRIB
        # anyway (store dos attributes, the default).
        "map archive" = "no";
        "create mask" = "0660";
        "force create mode" = "0660";
        "directory mask" = "0770";
        "force directory mode" = "0770";

        "access based share enum" = "yes";
        "hide files" = "/~$*.doc?/~$*.xls?/~$*.ppt?/";
        "hide dot files" = "no";
        "use sendfile" = "yes";
        "local master" = "no";

        # No printers on a NAS; stops smbd from looking for a printcap/CUPS.
        "load printers" = "no";
        printing = "bsd";
        "printcap name" = "/dev/null";
        "disable spoolss" = "yes";
      };

      personal_folder = {
        comment = "Home Directories";
        # /home/<user>, i.e. the @home/<user> subvolume (ingo's on pool1, jonaa's on pool2); no force
        # user here
        path = "%H";
        browseable = "yes";
        "read only" = "no";
        "valid users" = [ "@ughomeusers" ];
        # Clients (Ingo's) create files 666 and dirs 777; cap them so a home stays private to its
        # owner (+ read for the group). Only caps: jonaa's 600/700 trees are unaffected.
        "create mask" = "0640";
        "directory mask" = "0750";
      }
      // recycle "/home" "%u";

      Media = gated {
        path = "/volume1/Media";
        mountPoint = "/volume1";
        users = [
          "@admin"
          "paperless"
          "@Family"
        ];
        comment = "Media share directory";
      };
      Paperless = gated {
        path = "/volume1/Paperless";
        mountPoint = "/volume1";
        users = [
          "@Family"
          "@admin"
          "paperless"
        ];
        comment = "Paperless share directory";
        withRecycle = true;
      };
      Archive = gated {
        path = "/volume1/Archive";
        mountPoint = "/volume1";
        users = [ "@admin" ];
        comment = "Archive share directory";
        withRecycle = true;
        hideUnreadable = false; # as on UGOS
      };
      # The Archive for GPU jobs on kaine: read-only, one account, one address. kaine mounts it
      # as root for its `pi` user (Pi Roam's SSH host there), which itself can't reach the LAN.
      archive-kaine = {
        path = "/volume1/Archive";
        comment = "Archive, read-only, for GPU jobs on kaine";
        browseable = "no";
        "read only" = "yes";
        "valid users" = [ "kaine-pi" ];
        "force user" = "jonaa"; # reads as jonaa, like Archive; nothing can be written
        "force group" = "admin";
        "hide unreadable" = "no";
        "hosts allow" = [ "192.168.178.67" ];
        "hosts deny" = [ "ALL" ];
      }
      // guarded "/volume1";
      Games = gated {
        path = "/volume1/Games";
        mountPoint = "/volume1";
        users = [ "@admin" ];
        comment = "Games share directory";
        withRecycle = true;
      };
      Projects = gated {
        path = "/volume1/Projects";
        mountPoint = "/volume1";
        users = [
          "@admin"
          "paperless"
        ];
        comment = "Projects share directory";
        withRecycle = true;
      };
      Resources = gated {
        path = "/volume1/Resources";
        mountPoint = "/volume1";
        users = [
          "@admin"
          "paperless"
        ];
        comment = "Resources share directory";
        withRecycle = true;
      };
      Unsorted =
        gated {
          path = "/volume2/Unsorted";
          mountPoint = "/volume2";
          users = [
            "@admin"
            "paperless"
          ];
          comment = "Unsorted share directory";
        }
        // {
          "invalid users" = invalidUsers ++ [ "ingo" ]; # as on UGOS
        };

      # UGOS exposed the restic USB disk read-write to every SMB user. Narrowed to @admin,
      # read-only. TODO(Jona): keep it at all? Without UGOS's `admin users` the restic repo
      # (0700 root) is not readable through it anyway.
      tier1-backup = {
        comment = "tier1-backup share directory";
        path = "/mnt/tier1-backup";
        browseable = "yes";
        "read only" = "yes";
        "valid users" = [ "@admin" ];
      }
      // guarded "/mnt/tier1-backup";
    };
  };

  # Windows network discovery (UGOS ran wsdd2), on the LAN only.
  services.samba-wsdd = {
    enable = true;
    hostname = "NAS";
    interface = "lan0";
  };

  networking.firewall.interfaces.lan0 = {
    allowedTCPPorts = [
      139 # smbd (NetBIOS session)
      445 # smbd
      5357 # wsdd (WS-Discovery HTTP)
    ];
    allowedUDPPorts = [
      137 # nmbd (names)
      138 # nmbd (datagrams)
      3702 # wsdd (WS-Discovery multicast)
    ];
  };

  # README rule 4: no Samba without the data. pool1 (/volume1 + /home) is a hard
  # precondition: it holds every share but Unsorted plus ingo's home. Requisite, not
  # RequiresMountsFor: a restart must never mount a pool an admin unmounted on purpose; it
  # fails instead. pool2 is only ordered after, not required: it is a single NVMe without
  # redundancy, and if it is gone Unsorted refuses connections (guard) while the pool1
  # shares stay reachable. The same goes for /home/jonaa (an NVMe subvolume mounted inside
  # /home, unit home-jonaa.mount): not required, so ingo's home and the pool1 shares stay up
  # without it, and jonaa's personal_folder then lands on the empty root-owned 000 directory
  # underneath (access denied, nothing is written to the HDD). The samba module already orders
  # nmbd before smbd.
  systemd.services =
    lib.genAttrs [ "samba-smbd" "samba-nmbd" ] (
      name:
      {
        requisite = mountUnits [
          "volume1"
          "home"
        ];
        after = mountUnits [
          "volume1"
          "home"
          "home-jonaa"
          "volume2"
        ];
      }
      # A config change (the module's restartTriggers) would restart smbd and drop every open SMB
      # session mid-copy. smbd re-reads smb.conf on SIGHUP (the module's ExecReload), so reload
      # instead. Catch: a samba package update then also only reloads, the new binary runs after
      # `systemctl restart samba-smbd` or the next reboot.
      // lib.optionalAttrs (name == "samba-smbd") { reloadIfChanged = true; }
    )
    // {
      # Only advertise a NAS that can serve: wsdd never runs without smbd and goes down with
      # it. Part of samba.target like smbd/nmbd (`systemctl start samba.target` brings all
      # three back); smbd must not pull wsdd itself, or the two jobs would reference each
      # other and outlive systemd's transaction GC.
      samba-wsdd = {
        bindsTo = [ "samba-smbd.service" ];
        after = [ "samba-smbd.service" ];
        wantedBy = [ "samba.target" ];
        partOf = [ "samba.target" ];
      };
    };
}
