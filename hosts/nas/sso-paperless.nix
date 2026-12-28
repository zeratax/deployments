# Paperless: "abdinghoff.org" as a second way to log in (sso.nix, group `paperless`).
#
# - Paperless does not match people by email. Everyone logs in the old way once and links the account:
#   profile (top right) -> Connect new social account -> abdinghoff.org. Nothing else about the user changes.
# - No sign-up: someone who has not linked yet gets "sign up closed", not a second, empty user.
# - Paperless' own passwords and API tokens keep working (scripts, apps without OIDC).
# - Swift Paperless (iPhone, iPad) logs in through Authelia itself, as the same client as the web page,
#   and hands the result to Paperless. An app can't keep a secret, so this client has none (a public
#   client): what protects the login is PKCE and the two fixed addresses it may return to.
{ ... }:
{
  imports = [
    ./sso.nix
    ./paperless.nix
  ];

  nas.sso.oidcClients.paperless = {
    group = "paperless";
    settings = {
      client_name = "Paperless";
      redirect_uris = [
        "https://paperless.abdinghoff.org/accounts/oidc/authelia/login/callback/"
        "x-paperless://oidc-callback" # Swift Paperless
      ];
      scopes = [
        "openid"
        "profile"
        "email"
      ];
    };
  };

  services.paperless.settings = {
    PAPERLESS_APPS = "allauth.socialaccount.providers.openid_connect";
    PAPERLESS_SOCIALACCOUNT_ALLOW_SIGNUPS = false;
    PAPERLESS_SOCIALACCOUNT_PROVIDERS = builtins.toJSON {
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
            secret = "";
            settings = {
              server_url = "https://auth.abdinghoff.org";
              token_auth_method = "none";
            };
          }
        ];
      };
    };
  };
}
