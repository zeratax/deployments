#!/usr/bin/env bash
# Adds qBittorrent's WebUI login to the sops secret media-vote-jobs-env in secrets/nas.yaml:
#
#   MEDIA_VOTE_QBITTORRENT_USER, MEDIA_VOTE_QBITTORRENT_PASSWORD
#
# With them the media-vote jobs talk to qBittorrent on 127.0.0.1:8080 and log in. Docker's
# userland proxy delivers those connections from the compose gateway, which is not in
# qBittorrent's auth whitelist, so without the login they get 403. That keeps both media-vote
# units loopback-only, independent of Docker's subnets; the web unit has no login. The login is
# the one Radarr's qBittorrent download client uses (qBittorrent has a single WebUI user), read
# from radarr.db on the NAS.
#
# Before anything is written, the login is tried once against 127.0.0.1:8080 on the NAS; it must
# set a session cookie (204, or 200 "Ok." on 4.x). Nothing is echoed, put on a command line or written to disk unencrypted: the values
# travel sqlite stdout -> shell variable -> (0600 files on the NAS's /run for the one curl)
# -> ssh stdout -> shell variable -> `sops set --value-stdin`. Values with a quote, a space or a
# newline are refused (EnvironmentFile quoting). Existing variables are never overwritten.
# Needs root ssh on the NAS (radarr.db) and the surface age key. Run from the repo root:
#
#   bash hosts/nas/media-vote-qbit-secret.sh
set -euo pipefail
NAS=root@192.168.178.161
F=hosts/nas/secrets/nas.yaml
S='["media-vote-jobs-env"]'

[ -f "$F" ] || { echo "run from the repo root ($F not found)" >&2; exit 1; }
cur=$(sops decrypt --extract "$S" "$F")
[ "$(grep -c '^MEDIA_VOTE_' <<<"$cur")" = 4 ] || { echo "media-vote-jobs-env: expected the 4 API keys" >&2; exit 1; }
if grep -q '^MEDIA_VOTE_QBITTORRENT_' <<<"$cur"; then
  echo "MEDIA_VOTE_QBITTORRENT_* already in media-vote-jobs-env: not overwriting" >&2
  exit 1
fi

qb=$(ssh -F /dev/null -i ~/.ssh/id_ed25519 "$NAS" bash -s <<'REMOTE'
set -euo pipefail
db=/volume2/docker/arr-stack/radarr/radarr.db
sel() {
  nix run --quiet nixpkgs#sqlite -- -readonly "$db" \
    "select json_extract(Settings,'\$.$1') from DownloadClients where Implementation='QBittorrent' and Enable=1 order by Id limit 1;" </dev/null 2>/dev/null
}
u=$(sel username); p=$(sel password)
check() { case "$2" in "" | *"'"* | *" "* | *$'\n'*) echo "$1: empty or contains a quote/space/newline" >&2; exit 1 ;; esac; }
check username "$u"; check password "$p"
d=$(mktemp -d /run/mv-qbit.XXXXXX); trap 'rm -rf "$d"' EXIT
printf '%s' "$u" > "$d/u"; printf '%s' "$p" > "$d/p"
# Success: a session cookie plus 204 (qBittorrent 5.x) or 200 "Ok." (4.x).
code=$(curl -sS -m 10 -o "$d/body" -D "$d/hdr" -w '%{http_code}' \
  --data-urlencode "username@$d/u" --data-urlencode "password@$d/p" http://127.0.0.1:8080/api/v2/auth/login)
sid=$(grep -i -c -E '^set-cookie: *(SID|QBT_SID_[0-9]+)=' "$d/hdr" || true)
if ! { [ "$sid" -ge 1 ] && { [ "$code" = 204 ] || { [ "$code" = 200 ] && [ "$(cat "$d/body")" = "Ok." ]; }; }; }; then
  echo "login on 127.0.0.1:8080 refused: HTTP $code, session cookie: $sid" >&2; exit 1
fi
printf "MEDIA_VOTE_QBITTORRENT_USER='%s'\nMEDIA_VOTE_QBITTORRENT_PASSWORD='%s'\n" "$u" "$p"
REMOTE
)
[ "$(grep -c '^MEDIA_VOTE_QBITTORRENT_' <<<"$qb")" = 2 ] || { echo "unexpected output from the NAS" >&2; exit 1; }

printf '%s\n%s\n' "$cur" "$qb" | jq -Rs . | sops set --value-stdin "$F" "$S"
unset cur qb

echo "media-vote-jobs-env now has (names only): $(sops decrypt --extract "$S" "$F" | cut -d= -f1 | tr '\n' ' ')"
echo "Commit secrets/nas.yaml in its own revision, then deploy."
