# Push notifications to Jona's phone via Home Assistant's notify REST API, the same way the
# nas-watchdog container does: POST $URL/api/services/notify/$TARGET with a Bearer token.
#
#   nas-notify <title> <message>      (config.nas.notify.command, for smartd, fans, ...)
#   onFailure = [ config.nas.notify.onFailure ];   (on any unit: reports its failure)
#
# Best effort by design: it never fails and gives up after a few seconds, so an alert can
# never break or stall the thing reporting it (mdadm's monitor waits for PROGRAM to exit).
# Every message also goes to the journal (`journalctl -t nas-notify`), delivered or not.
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

  nasNotify = pkgs.writeShellApplication {
    name = "nas-notify";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
      pkgs.jq
      pkgs.util-linux # logger
    ];
    text = ''
      title=''${1:-NAS}
      message=''${2:-}
      logger --tag nas-notify --priority daemon.warning -- "$title: $message" || true

      read_secret() { tr -d '\r\n' < "$1"; }
      if ! url=$(read_secret ${lib.escapeShellArg cfg.urlFile}) \
        || ! token=$(read_secret ${lib.escapeShellArg cfg.tokenFile}) \
        || ! target=$(read_secret ${lib.escapeShellArg cfg.targetFile}); then
        logger --tag nas-notify -- "not sent: Home Assistant secrets unreadable" || true
        exit 0
      fi

      body=$(jq -nc --arg title "$title" --arg message "$message" \
        '{title: $title, message: $message}')
      # The token goes in via --config on stdin, so it never shows up in the process list.
      if ! printf 'header = "Authorization: Bearer %s"\n' "$token" \
        | curl --silent --show-error --fail --connect-timeout 3 --max-time 8 --config - \
          --header 'Content-Type: application/json' --data "$body" \
          --output /dev/null "''${url%/}/api/services/notify/$target"; then
        logger --tag nas-notify -- "not sent: Home Assistant did not accept it" || true
      fi
      exit 0
    '';
  };

  # OnFailure= handler: names the unit and attaches the tail of its log. systemd also runs
  # it when a start is refused because a unit it needs is down (Requisite=); say which.
  reportFailure = pkgs.writeShellApplication {
    name = "nas-notify-failed";
    runtimeInputs = [
      pkgs.coreutils
      config.systemd.package
    ];
    text = ''
      unit=$1
      state=$(systemctl show --property=ActiveState --value "$unit" || true)
      result=$(systemctl show --property=Result --value "$unit" || true)
      if [ "$state" = failed ]; then
        title="NAS: $unit failed ($result)"
      else
        title="NAS: $unit did not run (a unit it needs is down)"
      fi
      log=$(journalctl --unit="$unit" --boot --lines=8 --output=cat --no-pager 2>/dev/null | tail -c 700 || true)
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
      description = "`nas-notify <title> <message>`: best-effort push via Home Assistant.";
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
