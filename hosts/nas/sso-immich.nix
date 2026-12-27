# Immich: "log in with abdinghoff.org" next to its own login (sso.nix, group `photos`).
#
# - The first login links the Immich user with the same email. autoRegister is off: an address that
#   does not match is an error, not a second, empty account. So a new person needs an Immich user
#   first (Administration -> Users), with their LLDAP address.
# - Immich's own passwords keep working: the way in when Authelia is down, and for apps without OIDC.
# - Only the oauth settings below are fixed here, everything else stays editable on Immich's page.
#   storageLabelClaim must stay Immich's default: with another one a login changes storage labels.
{ config, lib, ... }:
let
  cfg = config.nas.sso;
in
{
  imports = [
    ./sso.nix
    ./immich.nix
  ];

  sops.secrets."immich-oidc-secret" = lib.mkIf cfg.useSops { sopsFile = ./secrets/sso-oidc.yaml; };

  nas.sso.oidcClients.immich = {
    group = "photos";
    secretDigest = lib.mkDefault "$pbkdf2-sha512$310000$K3c2iaDFzXtiNyKaS..uzQ$xHAheNwcJtrAvsvzVStdgc8lU3MsnFYgN.G6HgwgwGHjNirzIZqIHcMfSBIYtzlH9u1d7oHfsXgbQbt5BgFt6Q";
    settings = {
      client_name = "Immich";
      redirect_uris = [
        "https://photos.abdinghoff.org/auth/login"
        "https://photos.abdinghoff.org/user-settings"
        "app.immich:///oauth-callback" # the phone apps
      ];
      scopes = [
        "openid"
        "profile"
        "email"
      ];
      token_endpoint_auth_method = "client_secret_basic";
    };
  };

  # /run/immich/config.json holds the client secret, and immich.nix' UMask makes it world-readable.
  systemd.services.immich-server.serviceConfig.RuntimeDirectoryMode = "0700";

  services.immich.settings.oauth = {
    enabled = true;
    issuerUrl = "https://auth.abdinghoff.org";
    clientId = "immich";
    clientSecret._secret = "${cfg.secretsDir}/immich-oidc-secret";
    tokenEndpointAuthMethod = "client_secret_basic";
    scope = "openid email profile";
    buttonText = "Mit abdinghoff.org anmelden";
    autoRegister = false;
    autoLaunch = false;
  };
}
