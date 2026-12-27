#!/usr/bin/env bash
# Asks for the mail login Authelia sends its codes with and stores it as the sops secret
# `authelia-smtp-env` (an EnvironmentFile for ./sso.nix). Needs a key that can decrypt
# secrets/sso.yaml. Nothing is echoed, put on a command line or written unencrypted.
# Run from the repo root; running it again replaces the login:
#
#   nix-shell -p sops jq --run 'bash hosts/nas/authelia-smtp-secret.sh'
set -euo pipefail
F=hosts/nas/secrets/sso.yaml
[ -f "$F" ] || { echo "run from the repo root ($F not found)" >&2; exit 1; }

read -rp "Zoho login address of the mailbox: " user
read -rp "Plan, free or paid: " plan
case "$plan" in
  free) host=smtp.zoho.com ;;
  paid) host=smtppro.zoho.com ;;
  *) echo "answer free or paid" >&2; exit 1 ;;
esac
read -rsp "App password: " pass
echo
for v in "$user" "$pass"; do
  # Characters systemd and a shell read the same way without quotes.
  [[ $v =~ ^[A-Za-z0-9@._+-]+$ ]] || { echo "empty, or a character this script does not expect" >&2; exit 1; }
done

printf 'AUTHELIA_NOTIFIER_SMTP_ADDRESS=submissions://%s:465\nAUTHELIA_NOTIFIER_SMTP_USERNAME=%s\nAUTHELIA_NOTIFIER_SMTP_PASSWORD=%s\n' \
  "$host" "$user" "$pass" | jq -Rs . | sops set --value-stdin "$F" '["authelia-smtp-env"]'
echo "authelia-smtp-env stored in $F."
