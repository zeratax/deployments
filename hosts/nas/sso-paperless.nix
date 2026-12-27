# Paperless: "abdinghoff.org" as a second way to log in (sso.nix, group `paperless`).
#
# - Paperless does not match people by email. Everyone logs in the old way once and links the account:
#   profile (top right) -> Connect new social account -> abdinghoff.org. Nothing else about the user changes.
# - No sign-up: someone who has not linked yet gets "sign up closed", not a second, empty user.
# - Paperless' own passwords and API tokens keep working (the phone apps, scripts).
{ config, lib, ... }:
let
  cfg = config.nas.sso;
in
{
  imports = [
    ./sso.nix
    ./paperless.nix
  ];

  options.nas.sso.paperless = {
    env = lib.mkOption {
      type = lib.types.functionTo lib.types.str;
      readOnly = true;
      description = "The EnvironmentFile with the login provider, given the client secret.";
      default =
        clientSecret:
        "PAPERLESS_SOCIALACCOUNT_PROVIDERS='"
        + builtins.toJSON {
          openid_connect = {
            SCOPE = [
              "openid"
              "profile"
              "email"
            ];
            OAUTH_PKCE_ENABLED = true;
            APPS = [
              {
                provider_id = "authelia";
                name = "abdinghoff.org";
                client_id = "paperless";
                secret = clientSecret;
                settings = {
                  server_url = "https://auth.abdinghoff.org";
                  token_auth_method = "client_secret_basic";
                };
              }
            ];
          };
        }
        + "'\n";
    };
    envFile = lib.mkOption {
      type = lib.types.str;
      default = config.sops.templates."paperless-oidc-env".path;
      defaultText = lib.literalExpression ''config.sops.templates."paperless-oidc-env".path'';
      description = "Where that file is (another place in the VM test).";
    };
  };

  config = {
    sops = lib.mkIf cfg.useSops {
      secrets."paperless-oidc-secret".sopsFile = ./secrets/sso-paperless.yaml;
      # root:root 0400, read by systemd.
      templates."paperless-oidc-env" = {
        content = cfg.paperless.env config.sops.placeholder."paperless-oidc-secret";
        restartUnits = [ "paperless-web.service" ];
      };
    };

    nas.sso.oidcClients.paperless = {
      group = "paperless";
      secretDigest = lib.mkDefault "$pbkdf2-sha512$310000$FpljbQ1INagNCkrG58rAnQ$yM2Gd7SQtrLRFyq6y1Ah9qyilU4L0NKshAfb7vXr.ZUKrBTVkCs/geuL15qPp/4i/r7gU5.aKmq.pA37YuJzAw";
      settings = {
        client_name = "Paperless";
        redirect_uris = [ "https://paperless.abdinghoff.org/accounts/oidc/authelia/login/callback/" ];
        scopes = [
          "openid"
          "profile"
          "email"
        ];
        token_endpoint_auth_method = "client_secret_basic";
      };
    };

    services.paperless.settings = {
      PAPERLESS_APPS = "allauth.socialaccount.providers.openid_connect";
      PAPERLESS_SOCIALACCOUNT_ALLOW_SIGNUPS = false;
    };
    # Only the web unit talks to Authelia.
    systemd.services.paperless-web.serviceConfig.EnvironmentFile = [ cfg.paperless.envFile ];
  };
}
