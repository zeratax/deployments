#!/usr/bin/env bash
# Step 1 of CADDY-CUTOVER.md, for Jona (needs the surface age key): copies the two Hetzner Cloud DNS
# tokens Traefik uses today into secrets/nas.yaml as the sops secrets `acme-hetzner-dmnd` and
# `acme-hetzner-abdinghoff` (one bare token per secret: lego reads them as HETZNER_API_TOKEN_FILE).
# Nothing is echoed, put on a command line or written to disk unencrypted: each value travels
# ssh stdout -> shell variable -> `sops set --value-stdin`, and the optional API check reads it
# from curl's stdin config. Run from the repo root on surface while the traefik container runs:
#
#   bash hosts/nas/caddy-secret.sh          # copy both, then check each against the Hetzner API
#   bash hosts/nas/caddy-secret.sh --no-check
#
# The check: the token can list its zone (GET /v1/zones?name=<zone>, read-only). It proves the
# pairing token <-> zone, not that lego can write records; the staging rehearsal proves that.
set -euo pipefail
NAS=root@192.168.178.161
F=hosts/nas/secrets/nas.yaml
check=1
[ "${1:-}" = --no-check ] && check=0

[ -f "$F" ] || { echo "run from the repo root ($F not found)" >&2; exit 1; }

# secret name, variable in the traefik container, the zone it must see
pairs=(
  "acme-hetzner-dmnd HETZNER_API_TOKEN dmnd.sh"
  "acme-hetzner-abdinghoff HETZNER_API_TOKEN_ABDINGHOFF abdinghoff.org"
)

for p in "${pairs[@]}"; do
  read -r secret var _ <<<"$p"
  if sops decrypt --extract "[\"$secret\"]" "$F" >/dev/null 2>&1; then
    echo "$secret already exists in $F: not overwriting" >&2
    exit 1
  fi
done

for p in "${pairs[@]}"; do
  read -r secret var zone <<<"$p"
  # Read on the NAS from the running container (the same value as traefik's .env). ssh fails, and so
  # does this script, on any refusal.
  tok=$(ssh -F /dev/null "$NAS" "VAR=$var bash -s" <<'REMOTE'
set -euo pipefail
v=$(docker exec traefik printenv "$VAR" </dev/null) || { echo "$VAR not set in the traefik container" >&2; exit 1; }
[ -n "$v" ] || { echo "$VAR is empty" >&2; exit 1; }
case "$v" in *[[:space:]]* | *'"'* | *"'"*) echo "$VAR contains whitespace or a quote: handle by hand" >&2; exit 1 ;; esac
printf '%s' "$v"
REMOTE
  )
  [ -n "$tok" ] || { echo "empty token for $var" >&2; exit 1; }

  if [ "$check" = 1 ]; then
    n=$(printf 'header = "Authorization: Bearer %s"\n' "$tok" \
      | curl -s -m 20 --config - "https://api.hetzner.cloud/v1/zones?name=$zone" \
      | jq -r '.zones | length' 2>/dev/null || echo error)
    if [ "$n" != 1 ]; then
      unset tok
      echo "$var does not see zone $zone through the Hetzner Cloud API (got: $n): nothing written" >&2
      exit 1
    fi
    echo "$var: sees zone $zone"
  fi

  printf '%s' "$tok" | jq -Rs . | sops set --value-stdin "$F" "[\"$secret\"]"
  unset tok
  echo "$secret set ($(sops decrypt --extract "[\"$secret\"]" "$F" | wc -c) bytes)"
done

echo "Commit secrets/nas.yaml in its own revision (jj describe), then continue with CADDY-CUTOVER.md step 2."
