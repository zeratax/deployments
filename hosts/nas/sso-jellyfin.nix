# Jellyfin: "log in with abdinghoff.org" next to its own login (sso.nix, group `jellyfin`), through the
# community plugin K0lin/jellyfin-plugin-sso. Jellyfin has no OIDC of its own.
#
# - Works in the browser. TVs and apps: Quick Connect (sign in on the web, enter the code shown on the
#   TV under the user menu). Jellyfin's own passwords and all existing sign-ins keep working.
# - People are matched by user name, whatever its case (LLDAP: largebee, Jellyfin: LargeBee). The plugin
#   may not touch what a user may do (EnableAuthorization off): admin rights and libraries stay as set
#   on Jellyfin's page. Someone new gets a user that sees no library until an admin gives them some.
# - The plugin calls itself alpha, and it decides who is who. So one version, by hash, whose code was
#   read (5.1.1, 2026-12-28), and no plugin repository that would update it: watch its releases, read
#   the changes, change version and hash here.
# - jellyfin-sso-config writes plugin, settings and login button before every start. What an admin
#   changes about them on Jellyfin's page is gone after a restart.
# - To take it out: remove this file from default.nix, delete "plugins/SSO Authentication_*" and
#   plugins/configurations/SSO-Auth.xml in the state directory, empty the login disclaimer.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.nas.sso;
  version = "5.1.1";
  plugin =
    pkgs.runCommand "jellyfin-plugin-sso-${version}"
      {
        nativeBuildInputs = [ pkgs.unzip ];
        src = pkgs.fetchurl {
          url = "https://github.com/K0lin/jellyfin-plugin-sso/releases/download/v${version}/sso-authentication_${version}.zip";
          sha256 = "db126b4763bda3a3754fa2103232fc03ef1bf929cfeda35f2e9af39c875233b1";
        };
      }
      ''
        mkdir $out
        unzip -q $src -d $out
      '';
  configure = pkgs.writers.writePython3Bin "jellyfin-sso-config" { flakeIgnore = [ "E501" ]; } (
    builtins.readFile ./sso-jellyfin-config.py
  );
in
{
  imports = [
    ./sso.nix
    ./jellyfin.nix
  ];

  sops.secrets."jellyfin-oidc-secret" = lib.mkIf cfg.useSops {
    sopsFile = ./secrets/sso-jellyfin.yaml;
  };

  nas.sso.oidcClients.jellyfin = {
    group = "jellyfin";
    secretDigest = lib.mkDefault "$pbkdf2-sha512$310000$Eq0q8Yllx3wLKRJgLqjpGQ$.MC9Rr8WZKxQqancWe4Cjng5RFLV0kVWTH/Zd90JziKonXBtYoiK1V/42gQUYNG1q/Fl7ipk6p1oCVZ/Zt1F2Q";
    settings = {
      client_name = "Jellyfin";
      redirect_uris = [ "https://media.dmnd.sh/sso/OID/redirect/authelia" ];
      scopes = [
        "openid"
        "profile"
      ];
      token_endpoint_auth_method = "client_secret_post";
    };
  };

  systemd.services.jellyfin = {
    preStart = ''
      ${lib.getExe configure} /config ${plugin} ${version}.0
    '';
    serviceConfig.LoadCredential = [ "oidc-secret:${cfg.secretsDir}/jellyfin-oidc-secret" ];
  };
}
