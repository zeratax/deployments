# nas: Jellyfin as the native module (STAGE-B row 9). Held back by a stamp file until
# `jellyfin-cutover window` (./jellyfin-cutover.sh) has moved the container's state over: deploying
# this module changes nothing about the running container.
#
# - State: /volume2/docker/jellyfin-native/{config,cache} (next to the container's, so in the same
#   backup set without a new path in it), seen by the unit as /config and /cache like in the container. The database, system.xml and plugins store /config/... and /data/... paths.
# - A user of its own, `jellyfin`, not root and not jonaa. What it may do in the libraries:
#   read everything through group admin; write through ACLs (`jellyfin-library-acl`), because
#   Sonarr, Radarr and SMB make folders only their owner can write, and Jellyfin saves nfo files and
#   pictures next to the media. The ACLs are inherited by whatever is added later.
#   They also give group admin (Samba, Sonarr, Radarr) write access to what Jellyfin makes. A folder
#   moved in from elsewhere, or a chmod, goes without: a timer repairs those every night.
# - The unit sees only the libraries below, not the rest of the pools (Photos, Paperless, homes).
# - A new version migrates the database on its first start and the old one can't read it afterwards:
#   jellyfin-prepare copies the database first and refuses the start without a copy, or as an older
#   version than the last one. Back to the old version: stop jellyfin, put the old package back, copy
#   dumps/<was>-to-<now>-<time>/jellyfin.db over config/data/jellyfin.db (remove its -wal and -shm) and
#   dumps/.../config over config/config, write the old version into `version`, start.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.jellyfin;
  stateDir = "/volume2/docker/jellyfin-native";
  stamp = "${stateDir}/.native"; # written by the cutover, last
  libraryRoot = "/volume1/Media";
  libraries = [
    "Anime"
    "Anime Movies"
    "Books"
    "Filme"
    "Movies"
    "Music"
    "Sendungen"
    "Shows"
  ];
  poolMounts = [
    "volume1.mount"
    "volume2.mount"
  ];

  libraryPaths = map (l: "${libraryRoot}/${l}") libraries;

  # What jellyfin.service may do, asked as its user with its groups: `asJellyfin find ...`.
  asJellyfin = "setpriv --reuid=jellyfin --regid=jellyfin --groups=admin --";

  libraryAcl = pkgs.writeShellApplication {
    name = "jellyfin-library-acl";
    runtimeInputs = [
      pkgs.acl
      pkgs.coreutils
      pkgs.findutils
      pkgs.util-linux
    ];
    text = ''
      # Idempotent. Folders: write, and inherited. Files: only what Jellyfin itself rewrites, and
      # reading where the mode forbids it. `--repair`: only where something is missing.
      [ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 1; }
      cd / # find, as Jellyfin's user, has to get back to where it started
      libraries=(${lib.escapeShellArgs libraryPaths})
      sidecars=( -iname '*.nfo' -o -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.png' -o -iname '*.webp' -o -iname '*.srt' -o -iname '*.ass' -o -iname '*.lrc' )
      # Without the default entry for others, new folders would close to everyone outside group admin.
      folder=u:jellyfin:rwx,g:admin:rwx,d:u:jellyfin:rwx,d:g:admin:rwx,d:o::r-x
      for d in "''${libraries[@]}"; do [ -d "$d" ] || { echo "$d is missing" >&2; exit 1; }; done
      if [ "''${1:-}" != --repair ]; then
        # What the root container left behind.
        find "''${libraries[@]}" -xdev -uid 0 ! -type l -exec chmod g+rwX {} + -exec chown -h jellyfin:admin {} +
        find "''${libraries[@]}" -xdev -type d -exec setfacl -m "$folder" {} +
      fi
      # A folder closed to Jellyfin hides what is below it: until nothing new turns up.
      for _ in 1 2 3 4 5 6; do
        list=$(mktemp)
        { ${asJellyfin} find "''${libraries[@]}" -xdev -type d ! \( -readable -writable -executable \) -print0 2>/dev/null || true; } >"$list"
        [ -s "$list" ] || { rm "$list"; break; }
        xargs -0 -r setfacl -m "$folder" -- <"$list"
        rm "$list"
      done
      ${asJellyfin} find "''${libraries[@]}" -xdev -type f \( "''${sidecars[@]}" \) ! -writable -print0 \
        | xargs -0 -r setfacl -m u:jellyfin:rw-,g:admin:rw- --
      ${asJellyfin} find "''${libraries[@]}" -xdev -type f ! -readable -print0 \
        | xargs -0 -r setfacl -m u:jellyfin:r-- --
      left=$(${asJellyfin} find "''${libraries[@]}" -xdev \( -type d ! -writable -o -type f ! -readable \) -print | wc -l)
      [ "$left" = 0 ] || { echo "$left files or folders are still closed to Jellyfin" >&2; exit 1; }
    '';
  };

  prepare = pkgs.writeShellApplication {
    name = "jellyfin-prepare";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.findutils
      pkgs.sqlite
    ];
    text = ''
      now=${cfg.package.version}
      was=$(head -c 32 ${stateDir}/version 2>/dev/null || true)
      [[ $was =~ ^[0-9]+(\.[0-9]+)+$ ]] || { echo "${stateDir}/version does not say which version ran last, refusing to start" >&2; exit 1; }
      [ "$was" != "$now" ] || exit 0
      if [ "$(printf '%s\n' "$was" "$now" | sort -V | tail -1)" = "$was" ]; then
        echo "the database was last used by $was, $now is older and cannot read it: see jellyfin.nix, refusing to start" >&2
        exit 1
      fi
      dump=${stateDir}/dumps/$was-to-$now-$(date +%Y%m%d-%H%M%S)
      install -d -m 0700 "$dump.part"
      sqlite3 "file:${stateDir}/config/data/jellyfin.db?mode=ro" ".timeout 30000" ".backup '$dump.part/jellyfin.db'"
      [ "$(sqlite3 "$dump.part/jellyfin.db" 'pragma quick_check')" = ok ]
      cp -a ${stateDir}/config/config "$dump.part/config"
      mv "$dump.part" "$dump"
      echo "database copied before $was -> $now: $dump"
      # The three newest stay.
      find ${stateDir}/dumps -mindepth 1 -maxdepth 1 -type d -printf '%T@ %p\n' | sort -rn | tail -n +4 | cut -d' ' -f2- | xargs -r rm -rf --
      echo "$now" >${stateDir}/version.new
      mv ${stateDir}/version.new ${stateDir}/version
    '';
  };

  # Prints how many streams run on the server at 127.0.0.1:8096. Its argument is that server's
  # database, for a key (which is on no command line).
  streams = pkgs.writeShellApplication {
    name = "jellyfin-streams";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
      pkgs.jq
      pkgs.sqlite
    ];
    text = ''
      db=''${1:-${stateDir}/config/data/jellyfin.db}
      key=$(sqlite3 "file:$db?mode=ro" ".timeout 10000" 'select AccessToken from ApiKeys order by DateLastActivity desc limit 1')
      [ -n "$key" ] || { echo "no API key in $db" >&2; exit 1; }
      curl -fsS -m 20 -H @<(printf 'Authorization: MediaBrowser Token="%s"' "$key") http://127.0.0.1:8096/Sessions \
        | jq '[.[] | select(.NowPlayingItem != null)] | length'
    '';
  };

  cutover = pkgs.writeShellApplication {
    name = "jellyfin-cutover";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
      pkgs.findutils
      pkgs.gnugrep
      pkgs.gnused
      pkgs.jq
      pkgs.sqlite
      pkgs.util-linux
      config.systemd.package
      config.virtualisation.docker.package
      libraryAcl
      streams
    ];
    text = ''
      STATE=${stateDir}
      STAMP=${stamp}
      VERSION=${cfg.package.version}
      LIBRARIES=(${lib.escapeShellArgs libraryPaths})
    ''
    + builtins.readFile ./jellyfin-cutover.sh;
  };
in
{
  imports = [ ./notify.nix ];

  options.nas.jellyfin.streams = lib.mkOption {
    type = lib.types.package;
    readOnly = true;
    default = streams;
    description = "Prints how many streams run (auto-deploy.nix' in-use check).";
  };

  config = {
    # Fixed ids, as for the other services (users.nix): files on the pools belong to them.
    users.users.jellyfin.uid = 1150;
    users.groups.jellyfin.gid = 1150;

    environment.systemPackages = [
      cutover
      libraryAcl
      streams
    ];

    services.jellyfin = {
      enable = true;
      # The container's paths; config and log keep the module's places below dataDir, which are the
      # container's too.
      dataDir = "/config";
      cacheDir = "/cache";
    };

    # Not the module's rules: /config and /cache exist only in the unit, and the real directories are the
    # cutover's to make (tmpfiles runs before the pools are mounted).
    systemd.tmpfiles.settings.jellyfinDirs = lib.mkForce { };

    # Folders moved into a library, or changed by a chmod, have lost what the ACLs gave.
    systemd.services.jellyfin-library-acl = {
      description = "Jellyfin: access to what is new in the libraries";
      onFailure = [ config.nas.notify.onFailure ];
      after = poolMounts;
      requisite = poolMounts;
      unitConfig.ConditionPathExists = stamp;
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${lib.getExe libraryAcl} --repair";
        Nice = 15;
        IOSchedulingClass = "idle";
      };
    };
    systemd.timers.jellyfin-library-acl = {
      description = "Nightly: Jellyfin's access to the libraries";
      wantedBy = [ "timers.target" ];
      timerConfig.OnCalendar = "*-*-* 05:20:00"; # after the backups
    };

    systemd.services.jellyfin-prepare = {
      description = "Jellyfin: a copy of the database before a new version migrates it";
      onFailure = [ config.nas.notify.onFailure ];
      after = poolMounts;
      requisite = poolMounts;
      unitConfig.ConditionPathExists = stamp;
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe prepare;
        TimeoutStartSec = "30min";
      };
    };

    systemd.services.jellyfin = {
      onFailure = [ config.nas.notify.onFailure ];
      after = poolMounts ++ [
        "nas-roots-volume1.service"
        "jellyfin-prepare.service"
      ];
      requires = [ "jellyfin-prepare.service" ];
      requisite = poolMounts;
      unitConfig = {
        ConditionPathExists = stamp;
        # An empty mount point would look like every film was deleted.
        AssertPathIsMountPoint = [
          "/volume1"
          "/volume2"
        ];
        RequiresMountsFor = lib.mkForce [ ]; # /config and /cache are binds of the unit's own
      };
      environment = {
        # The address clients on the LAN are told to use, as in the container.
        JELLYFIN_PublishedServerUrl = "http://192.168.178.161:8096";
        XDG_CACHE_HOME = "/cache";
      };
      serviceConfig = {
        TemporaryFileSystem = [
          "/volume1:ro"
          "/volume2:ro"
          # The host's /data belongs to Immich, 0700 (immich.nix' mediaLocation): one of its own.
          "/data:ro"
        ];
        BindPaths = [
          "${stateDir}/config:/config"
          "${stateDir}/cache:/cache"
        ]
        ++ map (l: "\"${libraryRoot}/${l}:/data/${l}\"") libraries;
        ProtectHome = true;
        UMask = lib.mkForce "0002"; # where no ACL decides: group-writable, not private
        SupplementaryGroups = [
          "admin" # reads the libraries
          "render" # the iGPU
        ];
        # Stopping writes the database's log back; the module's 15 s would kill that on a busy disk.
        TimeoutSec = lib.mkForce null;
        TimeoutStartSec = 60;
        TimeoutStopSec = 90;
      };
    };

    # The ports the container has: clients on the LAN use them directly, Caddy goes through loopback.
    networking.firewall.allowedTCPPorts = [ 8096 ];
    networking.firewall.allowedUDPPorts = [ 7359 ]; # discovery
  };
}
