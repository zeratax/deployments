# Samba: the UGOS shares (README.md §Samba, rendered from UGOS's smbglb.conf/smbshare.conf),
# minus the UGOS-only bits (ug_xattr_filter, full_audit, `skip smb perm`, `admin users`).
#
# passdb: tdbsam, not managed declaratively. The UGOS NT hashes are imported once at the
# cutover, from the smbpasswd file exported in phase 0:
#   pdbedit -i smbpasswd:/path/to/ugos-smbpasswd -e tdbsam
# (the accounts must exist as UNIX users first; users.nix keeps the same names and uids).
{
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

  # Refuse the tree connect unless the share's filesystem is mounted, so a client never
  # sees (or writes into) the empty mount point of a missing pool or an absent USB disk.
  onMounted = mountPoint: {
    "root preexec" = "${pkgs.util-linux}/bin/mountpoint -q ${mountPoint}";
    "root preexec close" = "yes";
  };

  # Same recycle bin as UGOS (deleted files go to <share>/#recycle, keeping the tree).
  recycle = {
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
  };

  # Group-gated shares. Without UGACL nothing grants access to the share roots any more,
  # and the contents are jonaa:admin 0770 already, so every connection acts as
  # jonaa:admin on disk. `valid users` is checked against the connecting user, not the
  # forced one, so it still decides who gets in (write list = valid users, as on UGOS).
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
    // onMounted mountPoint
    // lib.optionalAttrs withRecycle recycle;
in
{
  services.samba = {
    enable = true;
    openFirewall = true;
    # Standalone server, local accounts only: winbindd has nothing to do.
    winbindd.enable = false;

    settings = {
      global = {
        workgroup = "WORKGROUP";
        "netbios name" = "NAS";
        "server string" = "%h";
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

        # New files 0660, directories 0770 (UGOS forced the same).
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
        path = "%H"; # /home/<user>, i.e. the @home/<user> subvolume; no force user here
        browseable = "yes";
        "read only" = "no";
        "valid users" = [ "@ughomeusers" ];
      }
      // onMounted "/home"
      // recycle;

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
      // onMounted "/mnt/tier1-backup";
    };
  };

  # Windows network discovery (UGOS ran wsdd2).
  services.samba-wsdd = {
    enable = true;
    openFirewall = true;
    hostname = "NAS";
  };

  # README rule 4: no Samba before the data is there. pool1 (/volume1 + /home) is required:
  # it holds every share but Unsorted plus all homes, so without it there is nothing to
  # serve and the daemons stay down. pool2 is only ordered after, not required: it is a
  # single NVMe with no redundancy, and if it is gone Unsorted refuses connections
  # (onMounted) while the pool1 shares stay reachable. Requiring it too would take every
  # share down with one non-redundant disk. nmbd follows smbd so the box is only
  # announced while it can actually serve.
  systemd.services = lib.genAttrs [ "samba-smbd" "samba-nmbd" ] (_: {
    unitConfig.RequiresMountsFor = [
      "/volume1"
      "/home"
    ];
    wants = [ "volume2.mount" ];
    after = [ "volume2.mount" ];
  });
}
