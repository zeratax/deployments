# The deployer's GitHub identity: the GitHub App "zx-auto-deployer" (App 6399195; Deployments read and
# write plus Metadata read, nothing else; installed on this repository only). It is a separate App from
# Roam's on purpose: whoever can create deployments can choose a request's lane, and only the owner and
# the request workflow may do that (AUTO-DEPLOY.md § Trust).
#
# nas-auto-deploy-github-token (root, no capabilities) mints a 1 h installation token every 45 min,
# limited to this repository and deployments: write, into /run/nas-auto-deploy-github/token (root 0600).
# nas-auto-deploy reads it on every run. The App's private key is the sops secret below; it never leaves
# root and never goes into argv (the JWT goes to curl on stdin).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  appId = 6399195;
  owner = "zeratax";
  repo = "deployments";
  runtimeDir = "nas-auto-deploy-github";

  mintToken = pkgs.writeShellApplication {
    name = "nas-auto-deploy-github-token";
    runtimeInputs = with pkgs; [
      openssl
      curl
      jq
      coreutils
    ];
    text = ''
      key=${config.sops.secrets."auto-deploy-github-app-key".path}
      b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }
      now=$(date +%s)
      h=$(printf '{"alg":"RS256","typ":"JWT"}' | b64url)
      p=$(printf '{"iat":%d,"exp":%d,"iss":"%s"}' $((now - 60)) $((now + 540)) "${toString appId}" | b64url)
      s=$(printf '%s.%s' "$h" "$p" | openssl dgst -sha256 -binary -sign "$key" | b64url)
      api() {
        printf 'Authorization: Bearer %s.%s.%s\n' "$h" "$p" "$s" \
          | curl -fsS --retry 3 -H @- \
              -H 'Accept: application/vnd.github+json' -H 'X-GitHub-Api-Version: 2022-11-28' "$@"
      }
      # Looked up rather than configured: a reinstalled App gets a new installation id.
      installation=$(api "https://api.github.com/repos/${owner}/${repo}/installation" | jq -r '.id // empty')
      if [ -z "$installation" ]; then
        echo "the App is not installed on ${owner}/${repo}" >&2
        exit 1
      fi
      resp=$(api -X POST -H 'Content-Type: application/json' \
        --data-raw '{"repositories":["${repo}"],"permissions":{"deployments":"write"}}' \
        "https://api.github.com/app/installations/$installation/access_tokens")
      token=$(jq -r '.token // empty' <<<"$resp")
      expires=$(jq -r '.expires_at // empty' <<<"$resp")
      if [ -z "$token" ]; then
        echo "GitHub's answer has no token" >&2
        exit 1
      fi
      tmp=$(mktemp -p "$RUNTIME_DIRECTORY" .token.XXXXXX)
      printf '%s' "$token" >"$tmp"
      chmod 0600 "$tmp"
      mv -f "$tmp" "$RUNTIME_DIRECTORY/token"
      echo "installation token renewed (installation $installation), expires $expires"
    '';
  };
in
{
  sops.secrets."auto-deploy-github-app-key" = {
    sopsFile = ./secrets/zx-auto-deployer-app.pem; # the App's private key, sops binary format
    format = "binary"; # root 0400: only nas-auto-deploy-github-token reads it
  };

  nas.autoDeploy.github.tokenFile = "/run/${runtimeDir}/token";

  systemd = lib.mkIf config.nas.autoDeploy.enable {
    services.nas-auto-deploy-github-token = {
      description = "Mint the NAS deployer's GitHub App token (deployments: write on ${owner}/${repo})";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe mintToken;
        User = "root";
        CapabilityBoundingSet = "";
        RuntimeDirectory = runtimeDir; # root 0700, kept between runs
        RuntimeDirectoryMode = "0700";
        RuntimeDirectoryPreserve = true;
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectSystem = "strict";
        ProtectHome = true;
      };
    };
    timers.nas-auto-deploy-github-token = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "1min";
        OnUnitActiveSec = "45min";
      };
    };
    # A run of the deployer right after boot waits for its first token.
    services.nas-auto-deploy = {
      wants = [ "nas-auto-deploy-github-token.service" ];
      after = [ "nas-auto-deploy-github-token.service" ];
    };
  };
}
