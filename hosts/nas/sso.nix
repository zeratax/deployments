# One account per person: LLDAP is the directory (users, passwords, groups), Authelia the login page
# at https://auth.abdinghoff.org that checks passwords against it. Both are the nixpkgs modules.
# This module only adds the two services: no app uses them yet, no existing login changes.
#
# - LLDAP listens on loopback only: LDAP on 3890, its web page on 17170. The page (create people,
#   set passwords, put people into groups) is http://<nas>:8084 for the LAN and the tailnet, through
#   caddy.nix. That hop is plain HTTP like the other LAN pages; `ssh -L 17170:127.0.0.1:17170`
#   avoids it.
# - People are made by hand on that page, never here (this repo is public). `lldap-provision` makes
#   what the config relies on: the groups below, and Authelia's own login. That one may read
#   everything and set passwords, except those of LLDAP's admins (group lldap_password_manager).
# - The admin login is `admin`, its password `lldap-admin-password` in secrets/sso.yaml. The config
#   wins: a password changed on the page is reset at the next start.
# - Authelia: password or passkey, one factor. People change their password in its settings and reset a
#   forgotten one by mail. That, and adding the first passkey, needs a code or link sent to their address
#   in LLDAP: someone without a real address needs LLDAP's admin. `admin` itself can't be reset here.
# - Apps that log in through Authelia (OIDC) each have a file of their own, sso-<app>.nix, which adds a
#   client below and sets up the app. Authelia lets in only the LLDAP group the client names.
# - Backups: both SQLite databases are dumped by backup/backup.sh. LLDAP's passwords also need
#   `lldap-key-seed`, Authelia's database `authelia-storage-key`: never change either.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.nas.sso;
  baseDn = "dc=abdinghoff,dc=org";
  ldapPort = 3890;
  httpPort = 17170;
  stateDir = "/var/lib/authelia-main";

  secretNames = [
    "lldap-admin-password"
    "lldap-jwt"
    "lldap-key-seed"
    "lldap-authelia-password"
    "authelia-jwt"
    "authelia-storage-key"
    "authelia-smtp-env" # ./authelia-smtp-secret.sh
  ];
  oidc = cfg.oidcClients != { };
  oidcSecretNames = [
    "authelia-oidc-hmac"
    "authelia-oidc-key"
  ];
  secret = name: "${cfg.secretsDir}/${name}";

  # Idempotent. Passwords travel by stdin and environment, never on a command line.
  provision = pkgs.writeShellApplication {
    name = "lldap-provision";
    excludeShellChecks = [ "SC2016" ]; # $n, $u, $g are GraphQL variables
    runtimeInputs = [
      pkgs.curl
      pkgs.jq
      config.services.lldap.package
    ];
    text = ''
      url=http://127.0.0.1:${toString httpPort}
      # login <user> <credential file>: prints a token.
      login() {
        jq -n --arg u "$1" --rawfile p "$CREDENTIALS_DIRECTORY/$2" '{username: $u, password: ($p | rtrimstr("\n"))}' \
          | curl -fsS --retry 30 --retry-delay 1 --retry-connrefused -H 'Content-Type: application/json' -d @- "$url/auth/simple/login" \
          | jq -er .token
      }
      token=$(login admin admin)

      # gql <query> <variables as JSON>: prints .data, fails on any GraphQL error.
      gql() {
        jq -n --arg q "$1" --argjson v "$2" '{query: $q, variables: $v}' \
          | curl -fsS -H 'Content-Type: application/json' -H @<(printf 'Authorization: Bearer %s' "$token") -d @- "$url/api/graphql" \
          | jq -e 'if .errors then error(.errors | tostring) else .data end'
      }

      groups=$(gql '{ groups { id displayName } }' '{}')
      for g in ${lib.escapeShellArgs cfg.groups}; do
        if ! jq -e --arg g "$g" 'any(.groups[]; .displayName == $g)' >/dev/null <<<"$groups"; then
          gql 'mutation($n: String!) { createGroup(name: $n) { id } }' "$(jq -n --arg n "$g" '{n: $n}')" >/dev/null
          echo "group $g created"
        fi
      done

      users=$(gql '{ users { id groups { displayName } } }' '{}')
      if ! jq -e 'any(.users[]; .id == "authelia")' >/dev/null <<<"$users"; then
        gql 'mutation($u: CreateUserInput!) { createUser(user: $u) { id } }' \
          '{"u": {"id": "authelia", "email": "authelia@localhost", "displayName": "Authelia (service)"}}' >/dev/null
        echo "user authelia created"
      fi
      in_group() { jq -e --arg g "$1" 'any(.users[]; .id == "authelia" and any(.groups[]; .displayName == $g))' >/dev/null <<<"$users"; }
      group_id() { jq -e --arg g "$1" '{g: (.groups[] | select(.displayName == $g) | .id)}' <<<"$groups"; }
      if ! in_group lldap_password_manager; then
        gql 'mutation($g: Int!) { addUserToGroup(userId: "authelia", groupId: $g) { ok } }' "$(group_id lldap_password_manager)" >/dev/null
        echo "authelia may set passwords"
      fi
      # What it was in while it could only read.
      if in_group lldap_strict_readonly; then
        gql 'mutation($g: Int!) { removeUserFromGroup(userId: "authelia", groupId: $g) { ok } }' "$(group_id lldap_strict_readonly)" >/dev/null
      fi
      # Only when Authelia's login does not work yet: the tool takes its token on the command line.
      if ! login authelia authelia >/dev/null 2>&1; then
        LLDAP_USER_PASSWORD=$(cat "$CREDENTIALS_DIRECTORY/authelia") \
          lldap_set_password --base-url "$url" --token "$token" --username authelia >/dev/null
        echo "password of authelia set"
      fi
    '';
  };
in
{
  imports = [ ./notify.nix ];

  options.nas.sso = {
    oidcClients = lib.mkOption {
      default = { };
      description = "Apps that log in through Authelia, by client id.";
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            group = lib.mkOption {
              type = lib.types.str;
              description = "The LLDAP group that may use the app.";
            };
            secretDigest = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              description = "pbkdf2 digest of the client secret (`authelia crypto hash generate pbkdf2`). null: a public client, without a secret, for apps on phones.";
            };
            settings = lib.mkOption {
              type = lib.types.attrsOf lib.types.anything;
              description = "The rest of Authelia's client entry.";
            };
          };
        }
      );
    };
    groups = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "jellyfin"
        "photos"
        "paperless"
        "admin"
      ];
      description = "LLDAP groups that decide who may use which app. Removing one here does not delete it.";
    };
    useSops = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Take the secrets from sops (off only in the VM test).";
    };
    secretsDir = lib.mkOption {
      type = lib.types.str;
      default = "/run/secrets";
      description = "Directory with one file per secret.";
    };
  };

  config = {
    # root:root 0400, handed to the units through LoadCredential=.
    sops.secrets = lib.mkIf cfg.useSops (
      lib.genAttrs secretNames (_: {
        sopsFile = ./secrets/sso.yaml;
      })
      // lib.optionalAttrs oidc (
        lib.genAttrs oidcSecretNames (_: {
          sopsFile = ./secrets/sso-oidc.yaml;
        })
      )
    );

    # The apps on this machine reach Authelia without the detour over the router and public DNS.
    networking.hosts = lib.mkIf oidc {
      "127.0.0.1" = [ "auth.abdinghoff.org" ];
      "::1" = [ "auth.abdinghoff.org" ];
    };

    services.lldap = {
      enable = true;
      settings = {
        ldap_host = "127.0.0.1";
        ldap_port = ldapPort;
        http_host = "127.0.0.1";
        http_port = httpPort;
        http_url = "http://192.168.178.161:8084";
        ldap_base_dn = baseDn;
        ldap_user_dn = "admin";
        ldap_user_email = "admin@localhost";
        force_ldap_user_pass_reset = "always";
        key_file = ""; # the key comes from the seed
      };
      environment = {
        LLDAP_LDAP_USER_PASS_FILE = "%d/admin";
        LLDAP_JWT_SECRET_FILE = "%d/jwt";
        LLDAP_KEY_SEED_FILE = "%d/key-seed";
      };
    };

    services.authelia.instances.main = {
      enable = true;
      secrets = {
        jwtSecretFile = secret "authelia-jwt";
        storageEncryptionKeyFile = secret "authelia-storage-key";
        oidcHmacSecretFile = lib.mkIf oidc (secret "authelia-oidc-hmac");
        oidcIssuerPrivateKeyFile = lib.mkIf oidc (secret "authelia-oidc-key");
      };
      environmentVariables.AUTHELIA_AUTHENTICATION_BACKEND_LDAP_PASSWORD_FILE = "%d/ldapPassword";
      settings = {
        theme = "auto";
        log = {
          level = "info";
          format = "text";
        };
        server.address = "tcp://127.0.0.1:9091/";
        authentication_backend = {
          ldap = {
            implementation = "lldap";
            address = "ldap://127.0.0.1:${toString ldapPort}";
            base_dn = baseDn;
            user = "uid=authelia,ou=people,${baseDn}";
          };
        };
        # For passwords set here from now on. The login page is public. Length counts, not special characters.
        password_policy.standard = {
          enabled = true;
          min_length = 12;
          require_uppercase = false;
          require_lowercase = false;
          require_number = false;
          require_special = false;
        };
        access_control = {
          default_policy = "one_factor";
          # Authelia hides passkey setup unless some rule asks for a second factor. This name does not
          # exist; the rule is only there for that.
          rules = [
            {
              domain = "second-factor.abdinghoff.org";
              policy = "two_factor";
            }
            # Dev servers (caddy.nix) show whatever a project is about: not for everyone with an account.
            {
              domain = "*.dev.internal.abdinghoff.org";
              subject = "group:admin";
              policy = "one_factor";
            }
            {
              domain = "*.dev.internal.abdinghoff.org";
              policy = "deny";
            }
          ];
        };
        # Whoever has a passkey confirms further ones with it instead of a one-time code.
        identity_validation.elevated_session.skip_second_factor = true;
        webauthn = {
          enable_passkey_login = true;
          # Otherwise a passkey login on the page itself is followed by a request for the password.
          experimental_enable_passkey_uv_two_factors = true;
          # Some browsers do not say whether a new key can log in on its own. Authelia then takes it for one
          # that cannot, and at the login says it does not know it. Every key made here can (see
          # discoverability below), so its first login may correct that. Documented as experimental and to
          # be replaced one day: the VM test sso-passkey fails when it goes.
          experimental_enable_passkey_upgrade = true;
          display_name = "abdinghoff.org";
          selection_criteria = {
            discoverability = "required"; # a passkey login has no username to look a key up by
            user_verification = "preferred";
          };
        };
        totp.disable = true;
        session.cookies = [
          {
            domain = "abdinghoff.org";
            authelia_url = "https://auth.abdinghoff.org";
          }
        ];
        identity_providers = lib.mkIf oidc {
          oidc = {
            authorization_policies = lib.mapAttrs (_: c: {
              default_policy = "deny";
              rules = [
                {
                  policy = "one_factor";
                  subject = "group:${c.group}";
                }
              ];
            }) cfg.oidcClients;
            clients = lib.mapAttrsToList (
              id: c:
              {
                client_id = id;
                client_secret = if c.secretDigest == null then "" else c.secretDigest;
                public = c.secretDigest == null;
                authorization_policy = id;
                consent_mode = "implicit"; # our own apps: no "allow access?" page
                require_pkce = true;
                pkce_challenge_method = "S256";
              }
              // lib.optionalAttrs (c.secretDigest == null) { token_endpoint_auth_method = "none"; }
              // c.settings
            ) cfg.oidcClients;
          };
        };
        storage.local.path = "${stateDir}/db.sqlite3";
        notifier = {
          # Logins must not depend on the mail server being up when Authelia starts.
          disable_startup_check = true;
          # Server, login and password come from the secret `authelia-smtp-env`.
          smtp = {
            sender = "abdinghoff.org <noreply@abdinghoff.org>";
            subject = "[abdinghoff.org] {title}";
          };
        };
        ntp.disable_failure = true; # logins must not depend on an NTP server at start
      };
    };

    # Fixed ids, as for the other services (users.nix): the allocator must not hand them out.
    users.users.authelia-main.uid = 1130;
    users.groups.authelia-main.gid = 1130;

    systemd.services = {
      lldap = {
        onFailure = [ config.nas.notify.onFailure ];
        serviceConfig = {
          LoadCredential = [
            "admin:${secret "lldap-admin-password"}"
            "jwt:${secret "lldap-jwt"}"
            "key-seed:${secret "lldap-key-seed"}"
          ];
          Restart = "on-failure";
          RestartSec = 5;
          RestartMode = "direct";
        };
      };

      lldap-provision = {
        description = "LLDAP groups and Authelia's login";
        wantedBy = [ "multi-user.target" ];
        requires = [ "lldap.service" ];
        after = [ "lldap.service" ];
        onFailure = [ config.nas.notify.onFailure ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = lib.getExe provision;
          DynamicUser = true;
          LoadCredential = [
            "admin:${secret "lldap-admin-password"}"
            "authelia:${secret "lldap-authelia-password"}"
          ];
          TimeoutStartSec = 120;
        };
      };

      authelia-main = {
        wants = [ "lldap-provision.service" ];
        after = [ "lldap-provision.service" ];
        onFailure = [ config.nas.notify.onFailure ];
        serviceConfig = {
          EnvironmentFile = secret "authelia-smtp-env";
          LoadCredential = [ "ldapPassword:${secret "lldap-authelia-password"}" ];
          RestartMode = "direct"; # one push when it gives up, not one per retry
        };
      };
    };
  };
}
