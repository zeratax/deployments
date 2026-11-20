# nas: pull-based deploys from FlakeHub. Design and rollout: ./AUTO-DEPLOY.md.
#
# A push to the `nas-deploy` branch builds nixosConfigurations.nas in CI, pushes it to FlakeHub
# Cache and publishes a private FlakeHub release with resolved store paths (.github/workflows/nas.yml).
# This timer resolves the newest release with `fh resolve`, substitutes the closure (never builds:
# max-jobs 0) and activates it. Nothing is evaluated on the NAS and no flake source is fetched.
#
# It does nothing, and notifies once, when:
#   - root is not logged in to FlakeHub, or the login expired (`fh resolve` fails),
#   - the release changes a package whose upgrade needs a person (statefulPackages: one-way DB
#     migrations, or a docker daemon restart that restarts every container).
# It skips quietly while a backup, offsite copy, scrub or another switch is running.
# A switch that fails (switch-to-configuration exits non-zero, e.g. a unit failed to start), or
# leaves sshd down or lan0 without an address, is rolled back to the generation that was running.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.nas.autoDeploy;

  deploy = pkgs.writeShellApplication {
    name = "nas-auto-deploy";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.iproute2
      pkgs.procps
      pkgs.util-linux # flock
      pkgs.fh
      config.nix.package
      config.systemd.package
    ];
    text = ''
      notify() { ${config.nas.notify.command} "NAS deploy: $1" "$2" || true; }
      # Notify about $2 only once per distinct key $3 (kept in $state/$1).
      notify_once() {
        if [ "$(cat "$state/$1" 2>/dev/null)" != "$4" ]; then
          notify "$2" "$3"
          echo "$4" > "$state/$1"
        fi
      }
      action=${lib.escapeShellArg cfg.action}
      ref=${lib.escapeShellArg "${cfg.flake}#nixosConfigurations.nas"}
      state=/var/lib/nas-auto-deploy

      # One deploy at a time. A manual deploy can take the same lock:
      #   flock /run/nas-auto-deploy.lock switch-to-configuration ...
      exec 9> /run/nas-auto-deploy.lock
      flock -n 9 || { echo "another deploy holds the lock"; exit 0; }
      if pgrep -f 'bin/switch-to-configuration' > /dev/null; then
        echo "a switch is already running"
        exit 0
      fi
      for unit in ${lib.concatStringsSep " " cfg.busyUnits}; do
        case "$(systemctl show -P ActiveState "$unit" 2>/dev/null)" in
          active | activating | reloading | deactivating)
            echo "$unit is running, trying again next time"
            exit 0
            ;;
        esac
      done

      if ! new=$(fh resolve "$ref"); then
        notify_once login-warned "FlakeHub login needed" \
          "fh resolve failed (expired or missing login?). As root: determinate-nixd login" failed
        exit 0
      fi
      rm -f "$state/login-warned"
      case "$new" in
        /nix/store/*-nixos-system-nas-*) ;;
        *) echo "fh resolve returned no NAS system: '$new'" >&2; exit 1 ;;
      esac
      cur=$(readlink -f /run/current-system)
      if [ "$new" = "$cur" ]; then
        exit 0
      fi
      # A release we refused or rolled back stays refused until a newer one comes along.
      if [ "$(cat "$state/refused" 2>/dev/null)" = "$new" ]; then
        exit 0
      fi
      if [ "$action" = dry-activate ] && [ "$(cat "$state/dry-run-seen" 2>/dev/null)" = "$new" ]; then
        exit 0
      fi
      echo "current $cur"
      echo "release $new"

      # Substitute only. A path that is not in the cache fails here instead of building on the box.
      nix-store --realise --option max-jobs 0 "$new" > /dev/null

      diff=$(nix store diff-closures "$cur" "$new" || true)
      printf '%s\n' "$diff"
      stateful=$(printf '%s\n' "$diff" | grep -E '^(${lib.concatStringsSep "|" cfg.statefulPackages}):' || true)
      if [ -n "$stateful" ]; then
        echo "$new" > "$state/refused"
        notify "manual deploy needed" "The release changes packages that need a person (dump first): $stateful"
        exit 0
      fi

      if [ "$action" = dry-activate ]; then
        "$new/bin/switch-to-configuration" dry-activate
        echo "$new" > "$state/dry-run-seen"
        notify "dry run" "Would switch to $(basename "$new"). Log: journalctl -u nas-auto-deploy"
        exit 0
      fi

      nix-env --profile /nix/var/nix/profiles/system --set "$new"
      rc=0
      "$new/bin/switch-to-configuration" switch || rc=$?
      # Let the restarts the switch queued finish before judging (this unit's own start job stays).
      for _ in $(seq 120); do
        [ -z "$(systemctl list-jobs --no-legend | grep -v ' nas-auto-deploy\.service ' || true)" ] && break
        sleep 1
      done
      problem=""
      [ "$rc" -eq 0 ] || problem="switch-to-configuration exited $rc"
      systemctl is-active --quiet sshd.service || problem="''${problem:+$problem; }sshd is not active"
      ip -4 -o addr show dev lan0 | grep -q ' inet ' || problem="''${problem:+$problem; }lan0 has no IPv4 address"

      if [ -n "$problem" ]; then
        nix-env --profile /nix/var/nix/profiles/system --set "$cur"
        "$cur/bin/switch-to-configuration" switch || true
        echo "$new" > "$state/refused"
        notify "rolled back" "$problem. Back on $(basename "$cur"); failed units: $(systemctl list-units --failed --plain --no-legend | cut -d' ' -f1 | tr '\n' ' ')"
        exit 0
      fi

      msg="Now on $(basename "$new")."
      if [ "$(readlink -f "$cur/kernel")" != "$(readlink -f "$new/kernel")" ]; then
        msg="$msg The kernel changed: reboot when convenient."
      fi
      notify "switched" "$msg"
    '';
  };
in
{
  imports = [ ./notify.nix ];

  options.nas.autoDeploy = {
    enable = lib.mkEnableOption "pull-based deploys of FlakeHub releases (see AUTO-DEPLOY.md)";
    action = lib.mkOption {
      type = lib.types.enum [
        "dry-activate"
        "switch"
      ];
      default = "dry-activate";
      description = "dry-activate only reports what a switch would do; switch activates it.";
    };
    flake = lib.mkOption {
      type = lib.types.str;
      default = "zeratax/deployments/0.1";
      description = "FlakeHub flake reference (org/flake/version requirement) of the releases.";
    };
    onCalendar = lib.mkOption {
      type = lib.types.str;
      default = "*:0/15";
    };
    busyUnits = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "restic-backup.service"
        "restic-offsite.service"
        "restic-offsite-irreplaceable.service"
        "btrfs-scrub.service"
      ];
      description = "Do not deploy while one of these is running.";
    };
    statefulPackages = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "immich"
        "paperless-ngx"
        "postgresql"
        "jellyfin"
        "docker" # a daemon restart restarts every container
      ];
      description = "Closure names (as `nix store diff-closures` prints them) whose change blocks an automatic deploy.";
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.services.nas-auto-deploy = {
      description = "Deploy the newest NAS release from FlakeHub";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      # The switch must not restart or stop the unit that runs it (as system.autoUpgrade does).
      restartIfChanged = false;
      unitConfig.X-StopOnRemoval = false;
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
        RandomizedDelaySec = "2min";
      };
    };
  };
}
