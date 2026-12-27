#!/usr/bin/env bash
# The quick checks of ../workflows/checks.yml: workflows, their scripts, and no secret in the change.
# By hand:
#   nix shell --inputs-from . nixpkgs-nas#{actionlint,shellcheck,zizmor,gitleaks} -c bash .github/scripts/lint.sh origin/main
#
#   lint.sh [BASE [HEAD]]   without BASE no secret scan
#
# The NAS's own scripts are not here: the build checks those (writeShellApplication runs shellcheck).
set -uo pipefail
base=${1:-}
head=${2:-HEAD}
cd "$(git rev-parse --show-toplevel)" || exit 1
failed=0
check() {
  echo "── $1"
  shift
  "$@" || failed=1
}

check "actionlint: workflows are valid" actionlint
check "shellcheck: .github/scripts" shellcheck .github/scripts/*.sh
# What a workflow lets strangers do: injection, loose permissions, unpinned actions. Actions are
# pinned in ../workflows/actions.lock, which zizmor reads since 1.32.
check "zizmor: workflows are safe" zizmor --offline --no-progress --quiet \
  --config .github/zizmor.yml --min-severity medium --min-confidence medium .github/workflows
if [ -n "$base" ]; then
  # The repository is public: a secret that was pushed is out, also if a later commit removes it.
  check "gitleaks: no secret in the new commits" \
    gitleaks git --no-banner --redact --verbose --log-opts "$base..$head" .
fi
exit "$failed"
