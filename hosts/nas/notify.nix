# Push notifications to Jona's phone via Home Assistant's notify REST API, the same way the
# nas-watchdog container does: POST $URL/api/services/notify/$TARGET with a Bearer token.
#
#   nas-notify <title> <message>      (config.nas.notify.command, for smartd, fans, ...)
#   onFailure = [ config.nas.notify.onFailure ];   (on any unit: reports its failure)
#
# nas-notify itself only logs the message (`journalctl -t nas-notify`, delivered or not) and
# hands the delivery to systemd as a transient unit, nas-notify-<uuid>.service, ordered after
# network-online.target and retrying for up to 5 minutes. So it returns within milliseconds and
# always exits 0, whoever calls it: mdadm's monitor waits for its PROGRAM, smartd for its
# -M exec, and the fan daemon's sandbox has no network at all (it reaches systemd over
# AF_UNIX). An alert from early in a boot, or while Home Assistant restarts, still arrives.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.nas.notify;
  secret = name: {
    sopsFile = ./secrets/nas.yaml;
    # root:root 0400; every caller (mdmonitor, systemd units, smartd) runs as root.
  };

  # The delivery, run as the transient unit. It reads the secrets itself, so the token is on no
  # command line, in no environment and in no log (it reaches curl via --config on stdin).
  # --retry-all-errors also retries a refused connection and 5xx answers; curl's backoff doubles
  # from 1 s, so it takes 8 retries to use the 300 s (5 would be over after about 30 s).
  nasNotifySend = pkgs.writeShellApplication {
    name = "nas-notify-send";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
      pkgs.jq
      pkgs.util-linux # logger
    ];
    text = ''
      title=''${1:-NAS}
      message=''${2:-}
      read_secret() { tr -d '\r\n' < "$1"; }
      if ! url=$(read_secret ${lib.escapeShellArg cfg.urlFile}) \
        || ! token=$(read_secret ${lib.escapeShellArg cfg.tokenFile}) \
        || ! target=$(read_secret ${lib.escapeShellArg cfg.targetFile}); then
        logger --tag nas-notify -- "not sent ($title): Home Assistant secrets unreadable" || true
        exit 0
      fi
      if ! body=$(jq -nc --arg title "$title" --arg message "$message" '{title: $title, message: $message}'); then
        logger --tag nas-notify -- "not sent ($title): message not encodable" || true
        exit 0
      fi
      if ! printf 'header = "Authorization: Bearer %s"\n' "$token" \
        | curl --silent --show-error --fail --connect-timeout 5 --max-time 20 \
          --retry 8 --retry-all-errors --retry-max-time 300 --config - \
          --header 'Content-Type: application/json' --data "$body" \
          --output /dev/null "''${url%/}/api/services/notify/$target"; then
        logger --tag nas-notify -- "not sent ($title): Home Assistant did not accept it" || true
      fi
      exit 0
    '';
  };

  # --expand-environment=no: a $ in a message (or a % for that matter) arrives as it was sent.
  nasNotify = pkgs.writeShellApplication {
    name = "nas-notify";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.util-linux # logger, setsid
      config.systemd.package # systemd-run
    ];
    text = ''
      title=''${1:-NAS}
      message=''${2:-}
      logger --tag nas-notify --priority daemon.warning -- "$title: $message" || true
      unit=nas-notify-$(cat /proc/sys/kernel/random/uuid 2>/dev/null || date +%s%N)
      if ! systemd-run --quiet --no-block --collect --expand-environment=no \
        --unit="$unit" --description="Push to Home Assistant: $title" \
        --property=Wants=network-online.target --property=After=network-online.target \
        ${lib.getExe nasNotifySend} "$title" "$message" > /dev/null 2>&1; then
        # No service manager to hand it to (or it refused the job): send from here, detached.
        logger --tag nas-notify -- "systemd-run failed, sending directly: $title" || true
        setsid --fork ${lib.getExe nasNotifySend} "$title" "$message" < /dev/null > /dev/null 2>&1 || true
      fi
      exit 0
    '';
  };

  # OnFailure= handler: names the unit and attaches the tail of its log. systemd also runs it
  # when a start is refused because a unit it needs is down (Requisite=: job result
  # "dependency"), and the unit may then still be "failed" from an earlier run. So the newest job
  # result journald has for the unit since its last state change decides first; journald can be
  # a moment behind the event, hence up to 3 s of retries before going by the unit state alone
  # (a crash of a running service logs no job result).
  reportFailure = pkgs.writeShellApplication {
    name = "nas-notify-failed";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.jq
      config.systemd.package
    ];
    text = ''
      unit=$1
      changed=$(systemctl show --property=StateChangeTimestampMonotonic --value "$unit" 2> /dev/null || true)
      case $changed in "" | *[!0-9]*) changed=0 ;; esac
      job=""
      for _ in $(seq 15); do
        job=$(journalctl --unit="$unit" --boot --output=json --lines=50 --no-pager 2> /dev/null \
          | jq -r --argjson since "$changed" \
            'select(.JOB_RESULT != null and (.__MONOTONIC_TIMESTAMP | tonumber) > $since) | .JOB_RESULT' \
            2> /dev/null | tail -n 1) || job=""
        [ -n "$job" ] && break
        sleep 0.2
      done
      state=$(systemctl show --property=ActiveState --value "$unit" 2> /dev/null || true)
      result=$(systemctl show --property=Result --value "$unit" 2> /dev/null || true)
      if [ "$job" = dependency ] || [ "$state" != failed ]; then
        title="NAS: $unit did not run (a unit it needs is down)"
      else
        title="NAS: $unit failed ($result)"
      fi
      log=$(journalctl --unit="$unit" --boot --lines=8 --output=cat --no-pager 2> /dev/null | tail -c 700 || true)
      ${lib.getExe nasNotify} "$title" "$log"
    '';
  };
in
{
  options.nas.notify = {
    command = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      default = lib.getExe nasNotify;
      defaultText = lib.literalExpression ''"''${nas-notify}/bin/nas-notify"'';
      description = "`nas-notify <title> <message>`: push via Home Assistant, handed to systemd at once (never blocks, always exits 0).";
    };
    onFailure = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      default = "nas-notify@%n.service";
      description = "Unit name for `onFailure`, reports the failing unit with its log tail.";
    };
    urlFile = lib.mkOption {
      type = lib.types.str;
      default = config.sops.secrets."ha-url".path;
      defaultText = lib.literalExpression ''config.sops.secrets."ha-url".path'';
      description = "File with Home Assistant's base URL. Overridable for the VM tests.";
    };
    tokenFile = lib.mkOption {
      type = lib.types.str;
      default = config.sops.secrets."ha-token".path;
      defaultText = lib.literalExpression ''config.sops.secrets."ha-token".path'';
      description = "File with a Home Assistant long-lived access token.";
    };
    targetFile = lib.mkOption {
      type = lib.types.str;
      default = config.sops.secrets."ha-notify-target".path;
      defaultText = lib.literalExpression ''config.sops.secrets."ha-notify-target".path'';
      description = "File with the notify service name, e.g. mobile_app_<phone>.";
    };
  };

  config = {
    sops.secrets = lib.genAttrs [ "ha-url" "ha-token" "ha-notify-target" ] secret;

    environment.systemPackages = [ nasNotify ];

    systemd.services."nas-notify@" = {
      description = "Report the failure of %i to Home Assistant";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${lib.getExe reportFailure} %i";
      };
    };
  };
}
