#!/usr/bin/env bash
# Step 0 of PAPERLESS-CUTOVER.md, for Jona (needs the surface age key): copies the running
# container's PAPERLESS_SECRET_KEY and PAPERLESS_IGNORE_DATES into secrets/nas.yaml as the
# sops secret `paperless-env` (an EnvironmentFile for ./paperless.nix). Nothing is echoed, put on a
# command line or written to disk unencrypted: the values travel ssh stdout -> shell variable ->
# `sops set --value-stdin`. Run from the repo root on surface:
#
#   bash hosts/nas/paperless-secret.sh
#
# Values are written single-quoted, which bash (paperless-manage sources the file) and systemd
# (EnvironmentFile=) read identically; a value containing a quote or a newline is refused.
set -euo pipefail
NAS=root@192.168.178.161
F=hosts/nas/secrets/nas.yaml
NAMES="PAPERLESS_SECRET_KEY PAPERLESS_IGNORE_DATES"

[ -f "$F" ] || { echo "run from the repo root ($F not found)" >&2; exit 1; }
if sops decrypt --extract '["paperless-env"]' "$F" >/dev/null 2>&1; then
  echo "paperless-env already exists in $F: not overwriting" >&2
  exit 1
fi

# Built on the NAS, held only in this variable. ssh fails (and so does this script) on any refusal.
env_text=$(ssh -F /dev/null "$NAS" "NAMES='$NAMES' bash -s" <<'REMOTE'
set -euo pipefail
for n in $NAMES; do
  v=$(docker exec paperless printenv "$n" </dev/null) || { echo "$n not set in the container" >&2; exit 1; }
  [ -n "$v" ] || { echo "$n is empty" >&2; exit 1; }
  case "$v" in *"'"* | *$'\n'*) echo "$n contains a quote or a newline: handle by hand" >&2; exit 1 ;; esac
  printf "%s='%s'\n" "$n" "$v"
done
REMOTE
)
[ "$(grep -c '^PAPERLESS_' <<<"$env_text")" = 2 ] || { echo "unexpected output from the NAS" >&2; exit 1; }

printf '%s\n' "$env_text" | jq -Rs . | sops set --value-stdin "$F" '["paperless-env"]'
unset env_text

echo "paperless-env set. Variables in it (names only):"
sops decrypt --extract '["paperless-env"]' "$F" | cut -d= -f1
echo "Commit secrets/nas.yaml in its own revision (jj describe), then deploy with paperless.nix imported."
