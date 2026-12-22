# Native Jellystat (STAGE-B row 12), replacing the cyfershepard/jellystat container + postgres:15.
#
# The upstream module (services/misc/jellystat.nix): a `jellystat` role and database in the shared
# native postgres, peer auth over /run/postgresql, no password. The container's data lived in the
# database `jfstat` (its POSTGRES_DB was only set on the db container, so the app used its default);
# here POSTGRES_DB is `jellystat`, and the cutover restores the `jfstat` dump into it.
#
# Why now: the image bundles Node 26.8.1 (Node2Shell CVE-2026-111497, CISA KEV; the JSON.parse RCE
# CVE-2026-143945) and upstream has published nothing newer. nixpkgs builds the same 1.1.12 on
# nodejs_24 (>= 24.22.1 has the fix).
#
# Cutover (one-off, as root; the container is stopped, never removed, so rollback = start it again):
#   cd /volume2/docker/jellystat && docker compose stop jellystat
#   docker exec jellystat-db pg_dump -U jellystat -Fc jfstat > /volume2/tmp/jellystat-cutover/jfstat.dump
#   docker compose stop jellystat-db
#   runuser -u postgres -- pg_restore -h /run/postgresql -d jellystat --no-owner --role=jellystat \
#     --exit-on-error /volume2/tmp/jellystat-cutover/jfstat.dump
#   touch <restoredStamp> && systemctl start jellystat
# Until the stamp exists the unit does not start, so it can neither migrate an empty database (the
# restore would then collide with its tables) nor fight the container for :3000.
#
# Jellyfin URL and API key are in the database (app_config.JF_HOST = the NAS's :8096), not here.
# After changing them, restart the unit: the main process reads them once (services/jellystat.md).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.jellystat;
  restoredStamp = "${config.services.postgresql.dataDir}/.jellystat-db-restored";

  # nixpkgs' wrapper `cd`s to share/jellystat, but jellystat runs from backend/ (upstream's
  # `npm start` = `cd backend && node server.js`): its task workers are spawned as
  # `new Worker("./tasks/…")`, relative to the cwd, so every scheduled task (hourly sync, full
  # sync, backup) failed with "Cannot find module …/share/jellystat/tasks/…" (2026-12-23). The
  # module's WorkingDirectory=…/backend doesn't help, the wrapper's cd overrides it. Same store
  # path, only the start directory differs; drop this once nixpkgs fixes the wrapper.
  jellystat = pkgs.runCommand "jellystat-${pkgs.jellystat.version}" {
    nativeBuildInputs = [ pkgs.makeWrapper ];
    inherit (pkgs.jellystat) version nodejs;
    meta.mainProgram = "jellystat";
  } ''
    mkdir -p $out/bin
    ln -s ${pkgs.jellystat}/share $out/share
    makeWrapper ${pkgs.jellystat.nodejs}/bin/node $out/bin/jellystat \
      --chdir ${pkgs.jellystat}/share/jellystat/backend \
      --add-flags ${pkgs.jellystat}/share/jellystat/backend/server.js
  '';
in
{
  imports = [ ./notify.nix ];

  assertions = [
    {
      assertion = lib.versionAtLeast cfg.package.nodejs.version "24.22.1";
      message = "jellystat's nodejs is older than 24.22.1 (Node2Shell, CVE-2026-111497).";
    }
  ];

  services.jellystat = {
    enable = true;
    package = jellystat;
    # 3000 as the container published it: LAN and tailnet only (the Fritz!Box forwards nothing
    # but Caddy's ports). Tailnet clients come in through the tailscale container's userspace proxy.
    openFirewall = true;
    settings = {
      TZ = "Europe/Berlin";
      # IPv4 and IPv6, as the docker-proxy listened (the module's default is 0.0.0.0).
      JS_LISTEN_IP = "::";
    };
    # The container's secret, so existing logins and API keys stay valid.
    secretFiles.JWT_SECRET = config.sops.secrets."jellystat-jwt".path;
  };

  sops.secrets."jellystat-jwt".sopsFile = ./secrets/nas.yaml;

  systemd.services.jellystat = {
    onFailure = [ config.nas.notify.onFailure ];
    unitConfig.ConditionPathExists = restoredStamp;
  };
}
