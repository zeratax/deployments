# Users and groups. The numeric ids are load-bearing: ~38 TB on the pools are owned by
# them (README.md §Users and groups), so every id is a literal and an assertion pins the
# merged result. Nothing may be allocated dynamically or created on the fly.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  uids = {
    jonaa = 1000;
    ingo = 1001;
    paperless = 1002;
    homeassistant = 1003;
  };
  gids = {
    admin = 10;
    users = 100; # same as NixOS's own `users` group (ids.gids.users), so no clash
    ughomeusers = 133;
    Family = 1000; # inside the range NixOS uses for normal users, hence the literal
  };

  # Numeric owners of container data under /volume2/docker (UGOS, 2026-11-01): 999 (the
  # postgres/redis/mariadb images; 999:0 and 999:999), 70 (alpine postgres), 2000, 2999.
  # NixOS hands out dynamic system ids from 999 downwards, so without a placeholder the
  # first service account without a fixed id would own that data (btrbk did). The dry-run
  # inventory (`find /volume2/docker -printf '%U:%G\n' | sort -u`) completes this list.
  containerIds = [
    70
    999
    2000
    2999
  ];
  # Locked, nologin placeholders (uid and gid) so the allocator skips these ids.
  reservedIds = lib.listToAttrs (map (id: lib.nameValuePair "ctr-${toString id}" id) containerIds);
  allUids = uids // reservedIds;
  allGids = gids // reservedIds;

  nologin = pkgs.shadow; # its shellPath is /bin/nologin

  # ingo's home lives on pool1, jonaa's on pool2 (mounted inside /home). None may be created on
  # the root fs when its pool is missing; storage.nix sets owner/mode once the home is mounted.
  noHome = {
    createHome = false;
  };
in
{
  sops.secrets."jonaa-password-hash" = {
    sopsFile = ./secrets/nas.yaml;
    # Decrypted before the users activation, so the hash exists when /etc/shadow is written.
    neededForUsers = true;
  };
  # The NAS recipient in .sops.yaml is derived from this host key (carried over from UGOS).
  # sops-nix only defaults to it when openssh is enabled; ssh.nix/base.nix may override.
  sops.age.sshKeyPaths = lib.mkDefault [ "/etc/ssh/ssh_host_ed25519_key" ];

  users.mutableUsers = false;

  users.groups = lib.mapAttrs (_: gid: { inherit gid; }) allGids;

  users.users =
    lib.mapAttrs (name: id: {
      uid = id;
      isSystemUser = true;
      group = name;
      description = "reserved for container data on /volume2/docker";
    }) reservedIds
    // {
      root.hashedPassword = "!"; # no password login; SSH keys are handled in ssh.nix

      jonaa = noHome // {
        uid = uids.jonaa;
        isNormalUser = true;
        group = "admin";
        extraGroups = [
          "users"
          "ughomeusers"
          "Family"
          "wheel"
          "video"
          "render"
        ];
        home = "/home/jonaa"; # subvolume @home/jonaa on pool2 (NVMe), mounted inside pool1's /home
        shell = pkgs.bashInteractive;
        hashedPasswordFile = config.sops.secrets."jonaa-password-hash".path;
        # The user services (archive-browser, home-briefing, ...) run without a login session.
        linger = true;
      };

      # SMB-only accounts: no login, no UNIX password. Their NT hashes live in Samba's passdb.
      ingo = noHome // {
        uid = uids.ingo;
        isNormalUser = true;
        group = "users";
        extraGroups = [
          "ughomeusers"
          "Family"
        ];
        home = "/home/ingo"; # subvolume @home/ingo, served as personal_folder
        shell = nologin;
      };

      paperless = noHome // {
        uid = uids.paperless;
        isNormalUser = true;
        group = "users";
        home = "/var/empty";
        shell = nologin;
      };

      # Denied on every share and unused on this box. Kept, locked, only so uid 1003 can't be
      # handed to a future account, which would silently own anything 1003 left on the pools.
      homeassistant = noHome // {
        uid = uids.homeassistant;
        isNormalUser = true;
        group = "admin";
        extraGroups = [ "users" ];
        home = "/var/empty";
        shell = nologin;
        hashedPassword = "!";
      };
    };

  # With linger, logind starts jonaa's user manager at boot. On an unmounted home it would
  # come up with no units and stay that way (the UGOS boot bug), and user services would
  # write into the empty mount point. The home is two mounts: /home (pool1) and, inside it,
  # /home/jonaa (the NVMe subvolume); without the second, /home/jonaa is only the empty
  # root:root 000 directory on pool1. Requisite, not RequiresMountsFor: the user manager
  # never mounts them or waits for them; with either down it fails at once. (logind's session
  # scopes require the home mount on their own, a systemd built-in, so for maintenance on
  # pool1 unmount /home/jonaa, then /home, and mask the mounts:
  # `systemctl mask --runtime volume1.mount home.mount`; /home/jonaa cannot mount without /home.)
  # After= the pools (ordering only): the user units assert those mounts, and a failed
  # assert is never retried, so the boot-time mounts must have settled first.
  # A plain, separately named drop-in: systemd.services."user@1000" would inject
  # PATH/TZDIR/LOCALE_ARCHIVE into the user manager (which hands its environment to every
  # user service), and a second module setting overrides for user@1000 can't collide.
  systemd.packages = [
    (pkgs.writeTextDir "lib/systemd/system/user@${toString uids.jonaa}.service.d/50-nas-home.conf" ''
      [Unit]
      Requisite=home.mount home-jonaa.mount
      After=home.mount home-jonaa.mount volume1.mount volume2.mount
    '')
  ];

  # Check the merged config, not just this file: a mkForce elsewhere, or a module that
  # grabs one of these ids, would mis-own files on the pools without any visible error.
  assertions =
    let
      holders =
        ids: attrs:
        lib.sort lib.lessThan (
          lib.attrNames (lib.filterAttrs (_: id: lib.elem id (lib.attrValues ids)) attrs)
        );
      expected = ids: lib.sort lib.lessThan (lib.attrNames ids);
      reserved = ids: toString (lib.sort lib.lessThan (lib.attrValues ids));
    in
    lib.mapAttrsToList (name: uid: {
      assertion = config.users.users.${name}.uid == uid;
      message = "users.users.${name}.uid must be ${toString uid}: files on the NAS pools are owned by it.";
    }) allUids
    ++ lib.mapAttrsToList (name: gid: {
      assertion = config.users.groups.${name}.gid == gid;
      message = "users.groups.${name}.gid must be ${toString gid}: files on the NAS pools are owned by it.";
    }) allGids
    ++ [
      {
        assertion = holders allUids (lib.mapAttrs (_: u: u.uid) config.users.users) == expected allUids;
        message = "uids ${reserved allUids} are reserved for ${toString (expected allUids)}.";
      }
      {
        assertion = holders allGids (lib.mapAttrs (_: g: g.gid) config.users.groups) == expected allGids;
        message = "gids ${reserved allGids} are reserved for ${toString (expected allGids)}.";
      }
      {
        assertion = !config.users.mutableUsers && config.users.enforceIdUniqueness;
        message = "users.mutableUsers must stay false and users.enforceIdUniqueness true on the NAS.";
      }
    ];
}
