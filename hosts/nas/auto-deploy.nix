# nas: pull deploys from FlakeHub, timed by lanes. Design, statuses and rollout: ./AUTO-DEPLOY.md.
#
# Every push to `main` builds nixosConfigurations.nas in CI, pushes it to FlakeHub Cache and publishes
# a private FlakeHub release with resolved store paths (.github/workflows/nas.yml). Merging a PR is the
# approval; .github/workflows/deploy-request.yml then creates a GitHub deployment request for
# environment `nas` with the PR's lane: `asap` (the default: only what this release interrupts is
# idle), `window` (big changes: everything on the NAS quiet for 30 min) or `now` (owner only: hard
# locks only). A release takes now over window over asap from the requests it covers.
#
# This timer (every 2 min, ./auto-deploy.sh) polls those requests, resolves the newest release with
# `fh`, substitutes its closure (never builds: max-jobs 0) and applies it when the lane allows,
# posting a deployment status at each step (queued "waiting for: ...", in_progress, success, failure).
# Nothing is evaluated on the NAS and no flake source is fetched.
#
# Every lane holds, and says so, while:
#   - a hard lock is on: a backup, offsite copy or scrub (busyUnits), another deploy (the lock file);
#   - the release changes a package whose upgrade needs a person (statefulPackages: one-way DB
#     migrations without a dump of their own): refused;
#   - the running system is no release of main (a hand deploy, which a switch would drop), until a
#     release is that system or an admin asks for `now` after it was activated.
# A switch that fails (switch-to-configuration exits non-zero, e.g. a unit failed to start), or
# leaves sshd down or lan0 (healthInterface) without an address, is rolled back to the generation
# that was running.
{
  config,
  options,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.nas.autoDeploy;
  host = config.networking.hostName;

  # pi-roam.nix: roam's home /var/lib/pi-roam, Roam's data in .local/share/pi.
  roamStore = "/var/lib/pi-roam/.local/share/pi/pis/default/server/store.sqlite";

  # In-use checks: exit 0 when idle; exit 1 when in use, saying what on stdout.
  roamRun = pkgs.writeShellApplication {
    name = "nas-in-use-roam-run";
    runtimeInputs = [
      pkgs.sqlite
      config.systemd.package
    ];
    text = ''
      # An agent run in progress: a conversation whose run is neither {"kind":"idle"} nor {"kind":"stopped"}
      # (an aborted run; it stays so until the conversation runs again). A restart kills it. No run: in use.
      systemctl is-active --quiet pi-roam.service || exit 0
      if ! runs=$(sqlite3 -readonly -cmd '.timeout 5000' ${lib.escapeShellArg roamStore} \
        "SELECT count(*) FROM \"pi.sessions.store:pi.sessions.conversations\" WHERE ifnull(json_extract(run, '\$.kind'), 'none') NOT IN ('idle', 'stopped')"); then
        echo "cannot read Roam's store"
        exit 2
      fi
      case $runs in
        "" | *[!0-9]*) echo "unexpected answer from Roam's store: $runs"; exit 2 ;;
        0) exit 0 ;;
        *) echo "$runs running"; exit 1 ;;
      esac
    '';
  };

  jellyfinStreams = pkgs.writeShellApplication {
    name = "nas-in-use-jellyfin-streams";
    runtimeInputs = [ config.systemd.package ];
    text = ''
      systemctl is-active --quiet jellyfin.service || exit 0
      if ! n=$(${lib.getExe config.nas.jellyfin.streams}); then
        echo "cannot ask Jellyfin"
        exit 2
      fi
      [ "$n" = 0 ] && exit 0
      echo "$n running"
      exit 1
    '';
  };

  # roam/vm.nix: roam-idle in the VM reports "busy: ..." when pi's processes change and "idle N min:
  # page cache dropped" after 5 idle minutes; the VM's console is its unit's journal on the NAS.
  vmCheck =
    name:
    pkgs.writeShellApplication {
      name = "nas-in-use-vm-${name}";
      runtimeInputs = [ config.systemd.package ];
      text = ''
        unit=${lib.escapeShellArg "microvm@${name}.service"}
        systemctl is-active --quiet "$unit" || exit 0
        inv=$(systemctl show -P InvocationID "$unit")
        last=$(journalctl --no-pager --quiet --output=cat --reverse --lines=1 \
          --grep='roam-idle.*: (busy: |idle [0-9]+ min: page cache dropped)' \
          "_SYSTEMD_INVOCATION_ID=$inv" || true)
        case $last in
          *"page cache dropped"*) exit 0 ;;
          *"busy: "*) echo "pi's processes run"; exit 1 ;;
          *) echo "running, not idle for 5 min yet"; exit 1 ;;
        esac
      '';
    };

  archiveJobs = pkgs.writeShellApplication {
    name = "nas-in-use-archive-jobs";
    runtimeInputs = [ config.systemd.package ];
    text = ''
      # archive-browser's nightly oneshots run for up to 95 min; a restart kills them.
      running=()
      for unit in archive-enrich.service archive-watch.service archive-embed.service; do
        case "$(systemctl show -P ActiveState "$unit")" in
          activating | active | deactivating | reloading) running+=("$unit") ;;
        esac
      done
      if [ ''${#running[@]} -gt 0 ]; then
        echo "''${running[*]}"
        exit 1
      fi
    '';
  };

  logins = pkgs.writeShellApplication {
    name = "nas-in-use-logins";
    runtimeInputs = [
      config.systemd.package
      pkgs.jq
    ];
    text = ''
      # Interactive logins: user sessions on a pseudo-terminal that logind does not count as idle
      # (input within IdleActionSec, 30 min by default). Agents' plain `ssh nas cmd` has no terminal.
      n=$(loginctl list-sessions --json=short \
        | jq '[.[] | select(.class == "user" and ((.tty // "") | startswith("pts/")) and (.idle != true))] | length')
      case $n in
        "" | *[!0-9]*) echo "cannot list sessions"; exit 2 ;;
        0) exit 0 ;;
        *) echo "$n session(s)"; exit 1 ;;
      esac
    '';
  };

  checksFile = pkgs.writeText "nas-auto-deploy-checks.tsv" (
    lib.concatStrings (
      lib.mapAttrsToList (
        name: c:
        lib.optionalString c.enable "${name}\t${
          if c.windowOnly then "1" else "0"
        }\t${c.command}\t${c.description}\t${lib.concatStringsSep " " c.units}\n"
      ) cfg.inUse
    )
  );

  deploy = pkgs.writeShellApplication {
    name = "nas-auto-deploy";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
      pkgs.diffutils # cmp
      pkgs.gitMinimal
      pkgs.gnugrep
      pkgs.gnused
      pkgs.iproute2
      pkgs.jq
      pkgs.procps
      pkgs.util-linux # flock
      pkgs.fh
      config.nix.package
      config.systemd.package
    ];
    text = ''
      action=${lib.escapeShellArg cfg.action}
      flake_ref=${lib.escapeShellArg cfg.flake}
      attr=${lib.escapeShellArg "nixosConfigurations.${host}"}
      host=${lib.escapeShellArg host}
      repo=${lib.escapeShellArg cfg.github.repository}
      environment=${lib.escapeShellArg cfg.github.environment}
      api=${lib.escapeShellArg cfg.github.apiUrl}
      web=${lib.escapeShellArg cfg.github.webUrl}
      token_file=${lib.escapeShellArg (toString cfg.github.tokenFile)}
      creators_json=${lib.escapeShellArg (builtins.toJSON cfg.github.creators)}
      max_age_days=${toString cfg.github.maxAgeDays}
      quiet_minutes=${toString cfg.quietMinutes}
      asap_warn_minutes=${toString cfg.asapWarnMinutes}
      lookback=${toString cfg.lookback}
      checks_file=${checksFile}
      stateful_re=${
        # An empty list matches nothing: no line has text before its start.
        lib.escapeShellArg (
          if cfg.statefulPackages == [ ] then "x^" else "^(${lib.concatStringsSep "|" cfg.statefulPackages}):"
        )
      }
      migrating_re=${lib.escapeShellArg "^(${lib.concatStringsSep "|" cfg.migratingPackages}):"}
      notify_cmd=${lib.escapeShellArg config.nas.notify.command}
      busy_units=(${lib.escapeShellArgs cfg.busyUnits})
      health_interface=${lib.escapeShellArg cfg.healthInterface}

    ''
    + builtins.readFile ./auto-deploy.sh;
  };

  checkType = lib.types.submodule {
    options = {
      enable = lib.mkEnableOption "this in-use check" // {
        default = true;
      };
      description = lib.mkOption {
        type = lib.types.strMatching "[^\t\n]+";
        description = "What is in use, as the deployment status says it (\"waiting for: <description>\").";
      };
      units = lib.mkOption {
        type = lib.types.listOf (lib.types.strMatching "[^\t\n ]+");
        default = [ ];
        description = "Units (glob patterns) whose restart or stop interrupts it: in the asap lane the check applies only when the release restarts or stops one of them.";
      };
      windowOnly = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Applies to the window lane only (asap never waits for it).";
      };
      command = lib.mkOption {
        type = lib.types.strMatching "[^\t\n]+";
        description = "Executable: exits 0 when idle, 1 when in use (saying what on stdout). Anything else counts as in use.";
      };
    };
  };
in
{
  imports = [ ./notify.nix ];

  options.nas.autoDeploy = {
    enable = lib.mkEnableOption "pull deploys of FlakeHub releases, timed by deployment requests (see AUTO-DEPLOY.md)";
    action = lib.mkOption {
      type = lib.types.enum [
        "dry-activate"
        "switch"
      ];
      default = "dry-activate";
      description = "dry-activate only reports what a switch would do (status inactive, \"dry run: would switch ...\"); switch activates it.";
    };
    flake = lib.mkOption {
      type = lib.types.strMatching "[^/]+/[^/]+/[^/]+";
      default = "zeratax/deployments/0.1";
      description = "FlakeHub flake reference (org/flake/version) of the releases.";
    };
    flakehubApiUrl = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "FlakeHub API for fh (FH_API_ADDR); null is fh's default. For the VM test.";
    };
    onCalendar = lib.mkOption {
      type = lib.types.str;
      default = "*:0/2";
      description = "When to look for due requests. A look without news costs one conditional GitHub request.";
    };
    lookback = lib.mkOption {
      type = lib.types.ints.positive;
      default = 20;
      description = "How many of the newest releases may be the running system before it counts as a hand deploy.";
    };
    quietMinutes = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 30;
      description = "window lane: every in-use check idle for this long.";
    };
    asapWarnMinutes = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 30;
      description = "asap lane: one push once a release has waited this long for what it interrupts.";
    };
    github = {
      repository = lib.mkOption {
        type = lib.types.str;
        default = "zeratax/deployments";
      };
      environment = lib.mkOption {
        type = lib.types.str;
        default = host;
        defaultText = lib.literalExpression "config.networking.hostName";
        description = "The deployment environment whose requests this host applies.";
      };
      tokenFile = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = null;
        example = "/run/nas-auto-deploy-github/token";
        description = "File with a GitHub token that may read deployments and write their statuses (a GitHub App installation token with deployments: write). Read on every run, so a timer may renew it.";
      };
      apiUrl = lib.mkOption {
        type = lib.types.str;
        default = "https://api.github.com";
      };
      webUrl = lib.mkOption {
        type = lib.types.str;
        default = "https://github.com";
        description = "For PR links in pushes.";
      };
      creators = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ "github-actions[bot]" ];
        description = "Only requests created by these logins count (the request workflow runs as github-actions[bot]). Empty: any.";
      };
      maxAgeDays = lib.mkOption {
        type = lib.types.ints.positive;
        default = 14;
        description = "Older requests are ignored.";
      };
    };
    healthInterface = lib.mkOption {
      type = lib.types.str;
      default = "lan0";
      description = "After a switch, this interface must have an IPv4 address, or the switch is rolled back.";
    };
    busyUnits = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "restic-backup.service"
        "restic-offsite.service"
        "restic-offsite-irreplaceable.service"
        "btrfs-scrub.service"
      ];
      description = "Hard locks: no lane deploys while one of these is running.";
    };
    statefulPackages = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      # None. Immich and Paperless dump their database before a new version migrates it (immich-prepare,
      # paperless-prepare); a postgres major fails the build (assertions in immich.nix and
      # paperless.nix), a minor needs no dump; docker.service is not restarted by a switch (docker.nix),
      # a new version starts with the next boot. Jellyfin copies its database too (jellyfin-prepare).
      default = [ ];
      description = "Closure names (as `nix store diff-closures` prints them) whose change makes a release need a person: refused in every lane.";
    };
    migratingPackages = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "immich"
        "jellyfin"
        "paperless-ngx"
      ];
      description = "Closure names whose new version migrates its database on the first start. Once a release that changes one is running, a failed unit doesn't roll it back: the old version can't read the migrated database. Losing sshd or the network still does.";
    };
    vms = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = lib.attrNames (config.microvm.vms or { });
      defaultText = lib.literalExpression "lib.attrNames config.microvm.vms";
      description = "microvm.nix VMs that get an in-use check (roam-idle's reports in their console).";
    };
    inUse = lib.mkOption {
      type = lib.types.attrsOf checkType;
      default = { };
      description = "In-use checks. window waits until all of them were idle for quietMinutes; asap waits only for those whose units the release restarts or stops; now waits for none.";
    };
  };

  config = lib.mkMerge [
    {
      nas.autoDeploy.inUse = {
        roam-run = {
          description = "a Roam agent run";
          units = [ "pi-roam.service" ];
          command = lib.getExe roamRun;
        };
        archive-jobs = {
          description = "archive-browser's nightly jobs";
          units = [
            "archive-browser.service"
            "archive-enrich.service"
            "archive-watch.service"
            "archive-embed.service"
          ];
          command = lib.getExe archiveJobs;
        };
        jellyfin-streams = lib.mkIf (options.nas ? jellyfin) {
          description = "someone watching on Jellyfin";
          units = [ "jellyfin.service" ];
          command = lib.getExe jellyfinStreams;
        };
        logins = {
          description = "an interactive SSH login";
          windowOnly = true;
          command = lib.getExe logins;
        };
      }
      // lib.listToAttrs (
        map (
          vm:
          lib.nameValuePair "vm-${vm}" {
            description = "VM ${vm} in use";
            units = [
              "microvm@${vm}.service"
              "microvm-virtiofsd@${vm}.service"
              "microvm-tap-interfaces@${vm}.service"
              "microvm-macvtap-interfaces@${vm}.service"
              "microvm-pci-devices@${vm}.service"
              "${vm}-ssh.service" # roam/vm.nix: the proxy Roam's connection goes through
            ];
            command = lib.getExe (vmCheck vm);
          }
        ) cfg.vms
      );
    }

    (lib.mkIf cfg.enable {
      assertions = [
        {
          assertion = cfg.github.tokenFile != null;
          message = "nas.autoDeploy.github.tokenFile: the deployer needs a GitHub token (deployments: write) to see requests and post statuses.";
        }
      ];

      systemd.services.nas-auto-deploy = {
        description = "Apply the newest NAS release from FlakeHub when a deployment request is due";
        after = [ "network-online.target" ];
        wants = [ "network-online.target" ];
        # The switch must not restart or stop the unit that runs it (as system.autoUpgrade does).
        restartIfChanged = false;
        unitConfig.X-StopOnRemoval = false;
        environment = lib.optionalAttrs (cfg.flakehubApiUrl != null) {
          FH_API_ADDR = cfg.flakehubApiUrl;
        };
        serviceConfig = {
          Type = "oneshot";
          ExecStart = lib.getExe deploy;
          StateDirectory = "nas-auto-deploy";
        };
        onFailure = [ config.nas.notify.onFailure ];
      };
      systemd.timers.nas-auto-deploy = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnCalendar = cfg.onCalendar;
          RandomizedDelaySec = "30s";
        };
      };
    })
  ];
}
