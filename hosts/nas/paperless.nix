# nas: Paperless-ngx as the native module (STAGE-B row 11). Not imported from ./default.nix yet:
# the cutover imports it, runbook and rehearsal results in ./PAPERLESS-CUTOVER.md, the window
# itself is ./paperless-cutover.sh.
#
# What decides whether the restored database keeps working:
# - Paths: the DB stores documents relative to MEDIA_ROOT (`filename` under documents/originals,
#   `archive_filename` under documents/archive, thumbnails by id), no absolute path anywhere
#   (rehearsal: 0 of 157 rows; storage paths and workflow triggers hold none either). So the
#   module points at the real directories, /volume1/Paperless/{media,consume}, no BindPaths:
#   `paperless-manage` (exporter, classifier, sanity checker) runs outside the units and has to
#   see the same tree. Data (index, classifier, logs) starts fresh in /var/lib/paperless: the
#   container's index is rebuilt anyway (3.3 changed its schema), its classifier does not load.
# - User: `paperless`, uid 1002 from users.nix (the SMB account the scanner logs in with), group
#   `users` as in users.nix. The module would make it uid 315 with its own group: the uid is forced
#   back here, users.nix' assertion pins it. The media tree is chowned to it in the window.
#   Share root /volume1/Paperless stays jonaa:admin 0770 (storage.nix): paperless gets traverse
#   only, by a named-user ACL; consume keeps its root:root 775 + g:admin ACL (installer 04) and
#   gains u:paperless:rwx (also default, for the subdirs the scanner creates). SMB access is as
#   today for everyone: media and export are read-only through the other bits, consume writable
#   through g:admin. UMask 0022 keeps new documents readable over SMB (the module's 0066 would not).
# - No tmpfiles rule on the pool: the module's `d` rules for media/consume would create them on
#   the empty mount point of an unmounted pool, and a paperless-owned dir below the jonaa-owned
#   share root trips tmpfiles' unsafe-path-transition check.
# - Postgres is the shared one (immich.nix): database and role `paperless`, peer auth over the
#   socket. Redis is the module's own instance (unix socket). Gotenberg is the module's, on loopback
#   3011 (jellystat's container has 3000). Tika is a CONTAINER (apache/tika 3.4.0.0-full, pinned by
#   digest, 127.0.0.1:9998 only), not nixpkgs' 2.9.3: that one is EOL and affected by CVE-2025-66516
#   (critical XXE), and nixpkgs has no 3.x. `configureTika` is off; the endpoints are set below.
# - Secrets: PAPERLESS_SECRET_KEY (same key as the container: sessions, signed values) and
#   PAPERLESS_IGNORE_DATES (the household's birthdays) are one sops env file, `paperless-env`.
#   Without it the build fails (sops-nix checks the key exists); the scheduler refuses to start
#   without a key in it, so the module can never generate a fresh one.
#
# Held back by a stamp like immich-server: a first start on an empty database would run the
# migrations and create the schema the restore then collides with.
{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:
let
  cfg = config.services.paperless;
  share = "/volume1/Paperless";
  # Written by ./paperless-cutover.sh after the restore. Next to the database for the same reasons
  # as immich.nix' stamp: it exists before /var/lib/paperless matters, and dies with the cluster.
  restoredStamp = "${config.services.postgresql.dataDir}/.paperless-db-restored";
  poolMount = "volume1.mount";
  envFile = config.sops.secrets."paperless-env".path;
  tikaPort = 9998;
  gotenbergPort = 3011;
  dumpDir = "/var/lib/paperless-dumps"; # root's; the three newest before-an-upgrade dumps
  units = [
    "paperless-scheduler"
    "paperless-task-queue"
    "paperless-consumer"
    "paperless-web"
  ];

  # paperless-prepare.service: as root before every scheduler start (the scheduler runs the
  # migrations, the others bind to it). Idempotent; also re-grants what a restore of the share from
  # a snapshot would drop. Its own unit, not an ExecStartPre=: a refusal there would put the
  # scheduler into its Restart= loop (five pushes, then the start limit) for something only a
  # human can fix; a failed Requires= dependency is never restarted.
  prepare = pkgs.writeShellScript "paperless-prepare" ''
    set -eu
    PATH=${
      lib.makeBinPath [
        pkgs.coreutils
        pkgs.findutils
        pkgs.gnugrep
        pkgs.acl
        pkgs.util-linux
        config.services.postgresql.package
      ]
    }
    # Never with a key the module made up: it must be the container's (PAPERLESS-CUTOVER.md).
    # A real value: not absent, not empty, not an empty quoted value (sops writes an empty key as two single quotes).
    grep -qE "^PAPERLESS_SECRET_KEY=([^'\"]|'[^']|\"[^\"])" ${envFile} \
      || { echo "no PAPERLESS_SECRET_KEY in ${envFile}, refusing to start" >&2; exit 1; }
    # The window chowns media before the stamp exists. Root-owned media would let paperless
    # start and then fail on every new document.
    owner=$(stat -c %u ${cfg.mediaDir})
    [ "$owner" = ${toString config.users.users.paperless.uid} ] \
      || { echo "${cfg.mediaDir} is owned by uid $owner, not paperless: chown missing" >&2; exit 1; }
    # -n: never recalculate the mask. Without it, adding a named entry would widen the mask of a
    # 0644 file to rw- and give its group (jonaa:admin) write access it never had.
    setfacl -n -m u:paperless:--x ${share}
    find ${cfg.consumptionDir} -xdev -type d -exec setfacl -n -m u:paperless:rwx,d:u:paperless:rwx {} +
    find ${cfg.consumptionDir} -xdev -type f -exec setfacl -n -m u:paperless:rw- {} +

    # A new version migrates the database, and the old one can't read it afterwards: dump it first (the
    # way back: that dump and the old package). The module notes the last migrated version in
    # src-version; none yet = nothing to save. Kept once made, so a retry after a half-done migration
    # doesn't replace the good dump. src-version is paperless' file: only a version gets into the name.
    was=$(head -c 32 ${cfg.dataDir}/src-version 2>/dev/null || true)
    if [[ $was =~ ^[0-9]+(\.[0-9]+)+$ ]] && [ "$was" != ${cfg.package.version} ]; then
      dump=${dumpDir}/paperless-$was-to-${cfg.package.version}.dump
      if [ ! -s "$dump" ]; then
        install -d -m 0700 ${dumpDir}
        runuser -u postgres -- pg_dump -h /run/postgresql -Fc paperless >"$dump.part" \
          || { echo "no dump of the database before $was -> ${cfg.package.version}, refusing to start" >&2; exit 1; }
        mv "$dump.part" "$dump"
        echo "database dumped before $was -> ${cfg.package.version}: $dump"
      fi
      find ${dumpDir} -name 'paperless-*.dump' -printf '%T@ %p\n' | sort -rn | tail -n +4 | cut -d' ' -f2- | xargs -r rm --
    fi
  '';
in
{
  imports = [ ./notify.nix ];

  # Paperless itself may move with nixpkgs: paperless-prepare dumps the database before a new version
  # migrates it. A postgres major can't: it needs its own dump and restore. brotli:
  # paperless.abdinghoff.org left brotli-block.yml on the strength of it (CVE-2026-111497, fixed in 1.2.1).
  assertions = [
    {
      assertion = config.services.postgresql.package.psqlSchema == "18";
      message = "The postgres major changed: dump and restore first (PAPERLESS-CUTOVER.md).";
    }
    {
      assertion = lib.versionAtLeast cfg.package.python.pkgs.brotli.version "1.2.1";
      message = "Paperless' python brotli is older than 1.2.1: put paperless back into Traefik's brotli-block.yml.";
    }
  ];

  # users.nix has the account (uid 1002, group users). The module sets uid 315 and home=dataDir
  # at normal priority; the uid is load-bearing, the home is the module's (not an SMB home:
  # paperless is not in @ughomeusers).
  users.users.paperless = {
    uid = lib.mkForce 1002;
    home = lib.mkForce cfg.dataDir;
  };

  sops.secrets."paperless-env" = {
    sopsFile = ./secrets/nas.yaml;
    # paperless-manage sources it after dropping to paperless (runuser), systemd reads it as root.
    owner = "paperless";
    mode = "0400";
    restartUnits = map (u: "${u}.service") units;
  };

  services.paperless = {
    enable = true;
    group = "users";
    # Traefik (a container) reaches it through the docker gateway (host.docker.internal), like
    # zellij and Immich. Not opened on lan0: today it has no host port at all.
    address = "0.0.0.0";
    port = 28981;
    domain = "paperless.abdinghoff.org"; # PAPERLESS_URL; configureNginx stays off
    mediaDir = "${share}/media";
    consumptionDir = "${share}/consume";
    database.createLocally = true;
    # Off: the module would run nixpkgs' tika 2.9.3 (see the header). Gotenberg and the Tika
    # container are wired up explicitly in `settings` below.
    configureTika = false;
    # null: all languages, i.e. the cached tesseract/ocrmypdf/paperless. A list would rebuild all three.
    tesseractLanguages = null;
    environmentFile = envFile;
    # From the container's environment (2026-11-10). Not carried over: OCR_LANGUAGES (image-only,
    # installs tesseract packs), DB*/REDIS/TIKA*/TIME_ZONE (the module), ADMIN_USER/PASSWORD (the
    # users are in the database), IGNORE_DATES and SECRET_KEY (paperless-env).
    settings = {
      PAPERLESS_OCR_LANGUAGE = "deu+eng";
      PAPERLESS_OCR_MODE = "auto";
      PAPERLESS_OCR_USER_ARGS = {
        optimize = 3;
      };
      PAPERLESS_OCR_ROTATE_PAGES = true;
      PAPERLESS_OCR_IMAGE_DPI = 300;
      PAPERLESS_OCR_MAX_IMAGE_PIXELS = 256000000;
      PAPERLESS_CONVERT_MEMORY_LIMIT = "4GB";
      PAPERLESS_FILENAME_FORMAT = "{{ created_year }}/{{ correspondent }}/{{ created }} {{ title }}";
      PAPERLESS_FILENAME_FORMAT_REMOVE_NONE = true;
      PAPERLESS_CONSUMER_RECURSIVE = true;
      PAPERLESS_CONSUMER_SUBDIRS_AS_TAGS = true;
      PAPERLESS_CONSUMER_ENABLE_BARCODES = true;
      PAPERLESS_CONSUMER_ENABLE_ASN_BARCODE = true;
      # v3: regexes against the file name (services/paperless.md, "v3 upgrade gotchas").
      PAPERLESS_CONSUMER_IGNORE_PATTERNS = [
        "\\.tmp$"
        "^\\.syncthing\\."
      ];
      PAPERLESS_CONSUMER_IGNORE_DIRS = [ "#recycle" ];
      PAPERLESS_CSRF_TRUSTED_ORIGINS = "https://paperless.abdinghoff.org";
      # Since 3.5 a set PAPERLESS_URL (`domain`) narrows the default `*` to that name + localhost;
      # 127.0.0.1 keeps loopback probes by IP working. The proxy passes the public Host through.
      PAPERLESS_ALLOWED_HOSTS = "paperless.abdinghoff.org,localhost,127.0.0.1";
      # Traefik's address on its docker network: the X-Forwarded-For it sets is trusted. All of
      # docker's private range, not the traefik network's own subnet: that subnet is only known
      # from the live box (`docker network inspect`) and is not read here. Paperless is reachable
      # only from the docker bridges and loopback (no firewall opening), so this widens nothing a
      # LAN client could use. Narrow it once the subnet is known.
      PAPERLESS_TRUSTED_PROXIES = "172.16.0.0/12";
      # One proxy in front. Unset, Paperless counts the addresses above instead, and two for the same
      # proxy (127.0.0.1 and ::1, caddy.nix) make every login a 500.
      PAPERLESS_ALLAUTH_TRUSTED_PROXY_COUNT = 1;
      # What `configureTika` would set, for the Tika container and the native Gotenberg.
      PAPERLESS_GOTENBERG_ENABLED = true;
      PAPERLESS_TIKA_GOTENBERG_ENDPOINT = "http://127.0.0.1:${toString gotenbergPort}";
      PAPERLESS_TIKA_ENABLED = true;
      PAPERLESS_TIKA_ENDPOINT = "http://127.0.0.1:${toString tikaPort}";
      PAPERLESS_TASK_WORKERS = 4;
      PAPERLESS_THREADS_PER_WORKER = 2;
    };
  };

  # Gotenberg as the module's configureTika would have it (the flags are paperless-ngx' own
  # docker-compose.sqlite-tika.yml), minus Tika.
  services.gotenberg = {
    enable = true;
    # Gotenberg 8: 9 rejects the `pdfa` field Paperless sends on every office conversion (400,
    # caught by tests/paperless.py). The 8.36.0 recipe, built against today's chromium/libreoffice.
    package = pkgs.callPackage "${inputs.nixpkgs-gotenberg8}/pkgs/by-name/go/gotenberg/package.nix" {
      buildGo126Module = pkgs.buildGoModule;
    };
    port = gotenbergPort;
    chromium.disableJavascript = true;
    extraArgs = [ "--chromium-allow-list=^file:///tmp/.*" ];
  };

  # Tika as a container through the NAS's docker (docker.nix), published on loopback only.
  # Pinned by the index digest (the tag stays for the reader; docker resolves the digest): 3.2.3 is
  # past CVE-2025-66516 (fixed in 3.2.2). A bump is deliberate: look the new digest up on the registry.
  # Restart policy: oci-containers runs `docker run --rm` under a systemd unit, so docker's own
  # --restart cannot be combined with it; Restart=always on the unit has the same effect (back after
  # a crash, a dockerd restart or a boot; `systemctl stop` keeps it stopped).
  virtualisation.oci-containers = {
    backend = "docker";
    containers.tika = {
      image = "apache/tika:3.4.0.0-full@sha256:33d96e4c936b4bc716e9ca310a2e8d93f609be55571e9f777ae247e85462306f";
      ports = [ "127.0.0.1:${toString tikaPort}:9998" ];
      extraOptions = [
        "--cap-drop=ALL"
        "--security-opt=no-new-privileges"
      ];
    };
  };

  # Only the data dir (root fs). 0700: it holds the search index, i.e. document text.
  systemd.tmpfiles.settings."10-paperless" = lib.mkForce {
    "${cfg.dataDir}".d = {
      inherit (cfg) user group;
      mode = "0700";
    };
    "${cfg.dataDir}/index".d = {
      inherit (cfg) user group;
    };
  };

  systemd.services = lib.mkMerge [
    {
      # Gotenberg 8.3x pushes OpenTelemetry metrics to localhost:4318 by default and logs a
      # failure every minute when nothing listens there.
      docker-tika = {
        serviceConfig.Restart = lib.mkForce "always";
        onFailure = [ config.nas.notify.onFailure ];
      };
      gotenberg.environment = {
        OTEL_SDK_DISABLED = "true";
        OTEL_METRICS_EXPORTER = "none";
        OTEL_TRACES_EXPORTER = "none";
        OTEL_LOGS_EXPORTER = "none";
      };
    }
    (lib.genAttrs units (_: {
      # Jona hears about a crash loop or a start refused because the pool is down.
      onFailure = [ config.nas.notify.onFailure ];
      after = [
        poolMount
        "nas-roots-volume1.service"
      ];
      requisite = [ poolMount ];
      unitConfig = {
        ConditionPathExists = restoredStamp;
        AssertPathIsMountPoint = "/volume1";
      };
      serviceConfig.UMask = lib.mkForce "0022";
    }))
    {
      paperless-prepare = {
        description = "Paperless: secret key, media owner, share ACLs and a dump before an upgrade";
        onFailure = [ config.nas.notify.onFailure ];
        after = [
          poolMount
          "nas-roots-volume1.service"
          "postgresql.target"
        ];
        requires = [ "postgresql.target" ];
        requisite = [ poolMount ];
        unitConfig = {
          ConditionPathExists = restoredStamp;
          AssertPathIsMountPoint = "/volume1";
        };
        serviceConfig = {
          TimeoutStartSec = "15min"; # the dump
          Type = "oneshot";
          ExecStart = prepare;
        };
      };
      paperless-scheduler = {
        # The module: RequiresMountsFor= on media and consume, which would MOUNT pool1 if an admin
        # unmounted it on purpose. Requisite= above instead.
        unitConfig.RequiresMountsFor = lib.mkForce [ cfg.dataDir ];
        requires = [ "paperless-prepare.service" ];
        after = [ "paperless-prepare.service" ];
        serviceConfig = {
          # preStart runs the migrations (and a search reindex if the index format changed): the
          # default 90 s would kill a long one half way. Rehearsed: see PAPERLESS-CUTOVER.md.
          TimeoutStartSec = "15min";
        };
      };
    }
  ];
}
