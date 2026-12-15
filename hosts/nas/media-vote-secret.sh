#!/usr/bin/env bash
# Fills the two sops secrets of ./media-vote.nix in secrets/nas.yaml (needs the surface age key):
#
#   media-vote-web-env    MEDIA_VOTE_SECRET (generated here: session tokens are encrypted with it)
#   media-vote-jobs-env   MEDIA_VOTE_JELLYFIN_KEY   (read from stdin: a dedicated Jellyfin API key)
#                         MEDIA_VOTE_RADARR_KEY     (Radarr's config.xml on the NAS)
#                         MEDIA_VOTE_SONARR_KEY     (Sonarr's config.xml on the NAS)
#                         MEDIA_VOTE_SEERR_KEY      (Seerr's settings.json, .main.apiKey)
#
# Nothing is echoed, put on a command line or written to disk unencrypted: the values travel
# ssh stdout / stdin -> shell variable -> `sops set --value-stdin`. Run from the repo root:
#
#   bash hosts/nas/media-vote-secret.sh                 (asks for the Jellyfin key, no echo)
#   some-command-printing-the-key | bash hosts/nas/media-vote-secret.sh
#
# Values are written single-quoted (systemd's EnvironmentFile= strips the quotes); a value with a
# quote, a space or a newline is refused. Existing secrets are never overwritten.
set -euo pipefail
NAS=jonaa@192.168.178.161
F=hosts/nas/secrets/nas.yaml

[ -f "$F" ] || { echo "run from the repo root ($F not found)" >&2; exit 1; }
for s in media-vote-web-env media-vote-jobs-env; do
  if sops decrypt --extract "[\"$s\"]" "$F" >/dev/null 2>&1; then
    echo "$s already exists in $F: not overwriting" >&2
    exit 1
  fi
done

if [ -t 0 ]; then
  read -rsp "Jellyfin API key for media-vote: " jf_key
  echo >&2
else
  IFS= read -r jf_key || true
fi
[[ "$jf_key" =~ ^[0-9a-fA-F]{32}$ ]] || { echo "the Jellyfin key must be 32 hex digits" >&2; exit 1; }

# Read on the NAS (jonaa can read the arr-stack configs), held only in this variable.
arr_text=$(ssh -F /dev/null "$NAS" bash -s <<'REMOTE'
set -euo pipefail
A=/volume2/docker/arr-stack
check() { case "$2" in "" | *"'"* | *" "* | *$'\n'*) echo "$1: empty or contains a quote/space/newline" >&2; exit 1 ;; esac; }
r=$(grep -oP '(?<=<ApiKey>)[^<]+' "$A/radarr/config.xml" | head -n 1); check radarr "$r"
s=$(grep -oP '(?<=<ApiKey>)[^<]+' "$A/sonarr/config.xml" | head -n 1); check sonarr "$s"
e=$(nix run --quiet nixpkgs#jq -- -r '.main.apiKey // empty' "$A/jellyseerr/settings.json" </dev/null); check seerr "$e"
printf "MEDIA_VOTE_RADARR_KEY='%s'\nMEDIA_VOTE_SONARR_KEY='%s'\nMEDIA_VOTE_SEERR_KEY='%s'\n" "$r" "$s" "$e"
REMOTE
)
[ "$(grep -c "^MEDIA_VOTE_" <<<"$arr_text")" = 3 ] || { echo "unexpected output from the NAS" >&2; exit 1; }

# 64 characters from the kernel's CSPRNG (the app wants at least 32).
secret=$(head -c 64 /dev/urandom | base64 -w0 | tr -dc 'A-Za-z0-9' | head -c 64)
[ "${#secret}" -ge 48 ] || { echo "secret generation failed" >&2; exit 1; }

printf "MEDIA_VOTE_SECRET='%s'\n" "$secret" | jq -Rs . | sops set --value-stdin "$F" '["media-vote-web-env"]'
printf "MEDIA_VOTE_JELLYFIN_KEY='%s'\n%s\n" "$jf_key" "$arr_text" | jq -Rs . | sops set --value-stdin "$F" '["media-vote-jobs-env"]'
unset secret jf_key arr_text

echo "media-vote secrets set. Variables (names only):"
for s in media-vote-web-env media-vote-jobs-env; do
  echo "  $s: $(sops decrypt --extract "[\"$s\"]" "$F" | cut -d= -f1 | tr '\n' ' ')"
done
echo "Commit secrets/nas.yaml in its own revision (jj describe), then deploy."
