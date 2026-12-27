#!/usr/bin/env bash
# What a change does to the NAS, found by evaluating it before and after; nothing is built.
#
#   - the VM tests whose derivation changed: only those can have another result, so only they run
#   - what it opens, lets in and runs (./exposure.nix): the comment ../workflows/checks.yml writes
#
# By hand, for the committed state:  bash .github/scripts/pr-plan.sh origin/main
#
#   pr-plan.sh [BASE [HEAD]]   without BASE: every test, no comparison (the weekly run)
#
# In CI it also writes the step outputs `tests` (a JSON list) and `exposure` (Markdown, empty when
# nothing in it changed).
set -euo pipefail
base=${1:-}
head=${2:-HEAD}
system=x86_64-linux
# Not in CI: replicas of the finished migration (the kexec dry run, the cutover installer). The
# installer contains the whole system, so it would run for nearly every PR.
# nas-base: fails about one run in three, on main too (a boot race on /home/jonaa, a btrbk timing, a
# hang while the NVMe mount is down). Take it out of this list once that is fixed.
skip='"installer" "dryrun" "nas-base"'
here=$(dirname "$(realpath "$0")")
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

flake() { echo "git+file://$(git rev-parse --show-toplevel)?shallow=1&rev=$(git rev-parse "$1^{commit}")"; }
tests() {
  nix eval --no-accept-flake-config --json "$(flake "$1")#checks.$system" --apply "
    c: builtins.mapAttrs (_: t: builtins.unsafeDiscardStringContext t.drvPath)
      (builtins.removeAttrs c [ \"deploy-schema\" \"deploy-activate\" $skip ])"
}
exposure() {
  nix eval --no-accept-flake-config --json "$(flake "$1")#nixosConfigurations.nas.config" \
    --apply "$(cat "$here/exposure.nix")"
}
output() {
  [ -n "${GITHUB_OUTPUT:-}" ] || return 0
  local end="end-$RANDOM$RANDOM"
  printf '%s<<%s\n%s\n%s\n' "$1" "$end" "$2" "$end" >> "$GITHUB_OUTPUT"
}

tests "$head" > "$tmp/tests"
if [ -z "$base" ]; then
  names=$(jq -c keys "$tmp/tests")
  echo "VM tests, all of them: $names"
  output tests "$names"
  exit
fi

# A test that is new, or was broken on main, counts as changed.
tests "$base" > "$tmp/tests-base" || echo '{}' > "$tmp/tests-base"
names=$(jq -c --slurpfile old "$tmp/tests-base" 'with_entries(select($old[0][.key] != .value)) | keys' "$tmp/tests")
# A change to the checks themselves runs everything once.
if git diff --name-only "$base" "$head" | grep -qxE '\.github/(workflows/checks\.yml|scripts/pr-plan\.sh)'; then
  names=$(jq -c keys "$tmp/tests")
fi
echo "VM tests to run: $names"
output tests "$names"

exposure "$base" > "$tmp/old"
exposure "$head" > "$tmp/new"
diff=$(jq -rn --slurpfile o "$tmp/old" --slurpfile n "$tmp/new" '
  def cut: if length > 40 then .[:40] + ["  … and \(length - 40) more"] else . end;
  [ $n[0] | keys_unsorted[] | . as $k
    | (($o[0][$k] // []) - $n[0][$k] | map("- " + .)) + ($n[0][$k] - ($o[0][$k] // []) | map("+ " + .))
    | select(length > 0) | ["# " + $k] + cut | join("\n") ]
  | join("\n\n") | gsub("`"; "")')
if [ -z "$diff" ]; then
  echo "No change in what the NAS opens, lets in or runs."
  output exposure ""
  exit
fi
# shellcheck disable=SC2016 # Markdown backticks
text=$(printf '**What this changes on the NAS** (evaluated, main → this PR)\n\n```diff\n%s\n```\n' "$diff")
echo "$text"
output exposure "$text"
