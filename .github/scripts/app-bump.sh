#!/usr/bin/env bash
# Bump an app's flake input to the newest commit of its main and, if every check holds, merge the bump.
# Run by ../workflows/app-bump.yml, which says why this is safe; by hand: DRY_RUN=1 (see the end).
#
#   plan     anything new on the app's main? Its CI green? Did an admin approve or merge each new commit?
#            Nothing new: close a bump PR that main has overtaken.
#   lock     nix flake update <input>, and check that only that input's part of flake.lock changed
#   publish  push bump/<input>, open or update its PR (with the upstream lane's label), merge if allowed
#
# Env: INPUT (the flake input), APP_REPO (owner/name), REPO (this repository), APP_TOKEN (reads
# APP_REPO), GH_TOKEN (this repository; publish writes with it), BOT_LOGIN (publish), STATE (a
# directory the steps share), DRY_RUN (non-empty: publish pushes and merges nothing).
#
# The repository is public and the app may be private: print and write no upstream PR titles or
# commit messages, only numbers and short hashes.
set -euo pipefail
cmd=${1:?usage: app-bump.sh plan|lock|publish}
: "${INPUT:?}" "${APP_REPO:?}" "${REPO:?}" "${APP_TOKEN:?}" "${STATE:?}"
ASAP_LABEL=${ASAP_LABEL:-deploy:asap}
NOW_LABEL=${NOW_LABEL:-deploy:now}
WINDOW_LABEL=${WINDOW_LABEL:-deploy:window}
base=main
branch=bump/$INPUT
mkdir -p "$STATE"

api() { gh api -H 'X-GitHub-Api-Version: 2022-11-28' "$@"; }
app_api() { GH_TOKEN=$APP_TOKEN api "$@"; }
output() { echo "$1=$2" >> "${GITHUB_OUTPUT:-/dev/null}"; }
note() { echo "$*"; [ -z "${GITHUB_STEP_SUMMARY:-}" ] || echo "$*" >> "$GITHUB_STEP_SUMMARY"; }
lock_rev() { jq -r --arg i "$INPUT" '.nodes[.nodes[.root].inputs[$i]].locked.rev' "$1"; }
is_app_admin() {
  local permission
  permission=$(app_api "repos/$APP_REPO/collaborators/$1/permission" --jq .permission 2> /dev/null || true)
  [ "$permission" = admin ]
}
# admin_approved NUMBER SHA: an admin of the app approved exactly the commit that was merged, and that is
# their last word. With auto-merge GitHub names whoever turned it on as the merger, which is the agent
# that opened the PR.
admin_approved() {
  local login reviews
  reviews=$(app_api --paginate "repos/$APP_REPO/pulls/$1/reviews" | jq -s 'add // []')
  while read -r login; do
    if [ -n "$login" ] && is_app_admin "$login"; then return 0; fi
  done < <(jq -r --arg sha "$2" '
    map(select(.user.login != null and (.state | IN("APPROVED", "CHANGES_REQUESTED", "DISMISSED"))))
    | group_by(.user.login) | map(max_by(.submitted_at))
    | .[] | select(.state == "APPROVED" and .commit_id == $sha) | .user.login' <<< "$reviews")
  return 1
}
# close_overtaken: main already has the app's newest commit, so an open bump PR (by hand: a push to main
# instead of its merge) has nothing left to do and would only conflict.
close_overtaken() {
  local n
  n=$(api "repos/$REPO/pulls?state=open&head=${REPO%%/*}:$branch" --jq '.[0].number // empty')
  [ -n "$n" ] || return 0
  if [ -n "${DRY_RUN:-}" ]; then
    note "Dry run: would close #$n, $base already has ${1:0:7}"
    return
  fi
  api "repos/$REPO/issues/$n/comments" \
    -f body="\`$base\` already has \`$INPUT\` at \`${1:0:7}\`, the newest commit, so there is nothing left to bump." > /dev/null
  api -X PATCH "repos/$REPO/pulls/$n" -f state=closed > /dev/null
  api -X DELETE "repos/$REPO/git/refs/heads/$branch" > /dev/null || true
  note "Closed #$n: $base already has ${1:0:7}"
}
lane_rank() {
  case $1 in
    now) echo 3 ;;
    window) echo 2 ;;
    *) echo 1 ;;
  esac
}
# upstream_lane NUMBER LABELS: the lane an app PR's labels ask for, by deploy-request's rules: now and
# asap count when an admin of the app added them last, window from anyone (it only delays).
upstream_lane() {
  local events by l
  has() { jq -e --arg l "$1" 'index($l) != null' <<< "$2" > /dev/null; }
  if ! has "$NOW_LABEL" "$2" && ! has "$ASAP_LABEL" "$2" && ! has "$WINDOW_LABEL" "$2"; then
    echo asap
    return
  fi
  events=$(app_api --paginate "repos/$APP_REPO/issues/$1/events" \
    --jq '.[] | select(.event == "labeled") | [.label.name, .actor.login] | @tsv')
  for l in "$NOW_LABEL" "$ASAP_LABEL"; do
    has "$l" "$2" || continue
    by=$(awk -F '\t' -v l="$l" '$1 == l { a = $2 } END { print a }' <<< "$events")
    if [ -n "$by" ] && is_app_admin "$by"; then
      [ "$l" = "$NOW_LABEL" ] && echo now || echo asap
      return
    fi
  done
  if has "$WINDOW_LABEL" "$2"; then echo window; else echo asap; fi
}

plan() {
  local locked ref head pr n pr_rev pr_parent runs bad cmp chain c by l lane=asap auto=true
  local -a prs=() why=()
  locked=$(lock_rev flake.lock)
  ref=$(jq -r --arg i "$INPUT" '.nodes[.nodes[.root].inputs[$i]].locked.ref // empty' flake.lock)
  ref=${ref#refs/heads/}
  [ -n "$ref" ] || ref=$(app_api "repos/$APP_REPO" --jq .default_branch)
  export REF=$ref
  head=$(app_api "repos/$APP_REPO/commits/$ref" --jq .sha)
  [[ $head =~ ^[0-9a-f]{40}$ ]] || { echo "::error::no head commit for $APP_REPO $ref: '$head'"; exit 1; }
  if [ "$head" = "$locked" ]; then
    note "$INPUT is up to date (${head:0:7})"
    close_overtaken "$head"
    return
  fi

  # An open bump PR with exactly this commit, on top of the current main: it waits for a review.
  pr=$(api "repos/$REPO/pulls?state=open&head=${REPO%%/*}:$branch" --jq '.[0] // empty')
  if [ -n "$pr" ]; then
    n=$(jq -r .number <<< "$pr")
    pr_rev=$(api -H 'Accept: application/vnd.github.raw+json' "repos/$REPO/contents/flake.lock?ref=$branch" | lock_rev /dev/stdin)
    pr_parent=$(api "repos/$REPO/commits/$(jq -r .head.sha <<< "$pr")" --jq '.parents[0].sha')
    if [ "$pr_rev" = "$head" ] && [ "$pr_parent" = "$(git rev-parse HEAD)" ]; then
      note "#$n already bumps $INPUT to ${head:0:7} and waits for a review"
      return
    fi
  fi

  # The app's own CI on that commit: wait while it runs, skip a red one.
  runs=$(app_api "repos/$APP_REPO/commits/$head/check-runs?per_page=100" --jq '[.check_runs[] | {name, status, conclusion}]')
  if [ "$(jq length <<< "$runs")" = 0 ]; then
    note "$APP_REPO ${head:0:7} has no CI result yet"
    return
  fi
  if jq -e 'any(.[]; .status != "completed")' <<< "$runs" > /dev/null; then
    note "$APP_REPO CI on ${head:0:7} is still running"
    return
  fi
  bad=$(jq -r '[.[] | select(.conclusion | IN("success", "skipped", "neutral") | not) | .name] | join(", ")' <<< "$runs")
  if [ -n "$bad" ]; then
    echo "::warning::$APP_REPO CI failed on ${head:0:7} ($bad): no bump"
    note "$APP_REPO CI failed on ${head:0:7}: no bump"
    return
  fi

  # Every commit on the app's main since the locked one, along first parents (the merge commits; a
  # rebase merge adds several), must belong to a merged PR that an admin of the app approved or merged.
  cmp=$(app_api "repos/$APP_REPO/compare/$locked...$head")
  chain='[]'
  if [ "$(jq -r .status <<< "$cmp")" != ahead ]; then
    auto=false
    why+=("the locked ${locked:0:7} is not an ancestor of ${head:0:7} (history rewritten?)")
  elif [ "$(jq .total_commits <<< "$cmp")" -gt 250 ]; then
    auto=false
    why+=("more than 250 new commits, too many to check")
  else
    chain=$(jq -c --arg head "$head" --arg base "$locked" '
      (reduce .commits[] as $c ({}; .[$c.sha] = ($c.parents[0].sha // null))) as $p
      | def walk: . as $s
          | if $s == $base then []
            elif $s == null or ($p | has($s) | not) then [null]
            else [$s] + ($p[$s] | walk) end;
        $head | walk' <<< "$cmp")
    if jq -e 'index(null) != null' <<< "$chain" > /dev/null; then
      auto=false
      why+=("the first-parent history from ${locked:0:7} to ${head:0:7} is incomplete")
      chain=$(jq -c 'map(select(. != null))' <<< "$chain")
    fi
  fi
  for c in $(jq -r '.[]' <<< "$chain"); do
    n=$(app_api "repos/$APP_REPO/commits/$c/pulls" \
      --jq '[.[] | select(.merged_at != null and .base.ref == env.REF)][0].number // empty')
    if [ -z "$n" ]; then
      auto=false
      why+=("${c:0:7} is on $ref without a merged PR")
      continue
    fi
    [[ " ${prs[*]} " == *" $n "* ]] && continue
    prs+=("$n")
    pr=$(app_api "repos/$APP_REPO/pulls/$n")
    by=$(jq -r '.merged_by.login // empty' <<< "$pr")
    if { [ -z "$by" ] || ! is_app_admin "$by"; } && ! admin_approved "$n" "$(jq -r .head.sha <<< "$pr")"; then
      auto=false
      why+=("no admin of $APP_REPO approved the merged commit of PR #$n or merged it (${by:-nobody known} did)")
    fi
    # The bump carries the upstream lanes: now over window over asap, as the deployer ranks them.
    l=$(upstream_lane "$n" "$(jq -c '[.labels[].name]' <<< "$pr")")
    if [ "$(lane_rank "$l")" -gt "$(lane_rank "$lane")" ]; then
      lane=$l
    fi
  done

  echo "$locked" > "$STATE/locked"
  echo "$head" > "$STATE/head"
  echo "$auto" > "$STATE/auto"
  echo "$lane" > "$STATE/lane"
  printf '%s\n' "${prs[@]}" | sed '/^$/d' > "$STATE/prs"
  printf '%s\n' "${why[@]}" | sed '/^$/d' > "$STATE/why"
  note "$INPUT ${locked:0:7} -> ${head:0:7}: PRs ${prs[*]:-none}, lane $lane, $([ "$auto" = true ] && echo 'merges itself' || echo 'needs a review')"
  for c in "${why[@]}"; do note "- $c"; done
  output todo true
}

lock() {
  local head new changed
  head=$(< "$STATE/head")
  cp flake.lock "$STATE/flake.lock.old"
  nix flake update "$INPUT"
  new=$(lock_rev flake.lock)
  if [ "$new" != "$head" ]; then
    echo "::error::nix locked ${new:0:7}, not the checked ${head:0:7} (did main move?); the next run starts over"
    exit 1
  fi
  changed=$(git diff --name-only)
  if [ "$changed" != flake.lock ]; then
    echo "::error::the update changed more than flake.lock: $changed"
    exit 1
  fi
  # Resolve both lock graphs from the root (node names may be renumbered): everything but this input
  # must stay the same, and in its own node only rev, revCount, lastModified and narHash may change.
  # Its own inputs (e.g. the nixpkgs it keeps for itself) follow its lock and may change.
  if ! jq -n -e --slurpfile a "$STATE/flake.lock.old" --slurpfile b flake.lock --arg i "$INPUT" '
    def res($n; $id): $n[$id] as $x
      | {locked: $x.locked, original: $x.original, flake: $x.flake,
         inputs: (($x.inputs // {}) | with_entries(.value |= (if type == "string" then res($n; .) else {follows: .} end)))};
    def rest($l): res($l.nodes; $l.root) | del(.inputs[$i]);
    def app($l): $l.nodes[$l.nodes[$l.root].inputs[$i]]
      | {original, flake, locked: (.locked | del(.rev, .revCount, .lastModified, .narHash))};
    $a[0] as $o | $b[0] as $n
    | $o.version == $n.version and rest($o) == rest($n) and app($o) == app($n)' > /dev/null; then
    echo "::error::flake.lock changed outside $INPUT's own entries"
    exit 1
  fi
  note "flake.lock: only $INPUT's entries changed"
}

publish() {
  local locked head auto lane main_sha title refs commit pr try bot_id l want
  local -a prs why
  locked=$(< "$STATE/locked")
  head=$(< "$STATE/head")
  auto=$(< "$STATE/auto")
  lane=$(< "$STATE/lane")
  mapfile -t prs < "$STATE/prs"
  mapfile -t why < "$STATE/why"
  main_sha=$(git rev-parse HEAD)
  title="$INPUT ${locked:0:7} → ${head:0:7}"
  refs=$(for n in "${prs[@]}"; do printf '%s#%s, ' "$APP_REPO" "$n"; done)
  refs=${refs%, }
  {
    echo "Bumps the flake input \`$INPUT\` from \`${locked:0:7}\` to \`${head:0:7}\`${refs:+ ($refs)}."
    echo
    echo "- **NAS build:** passes with this lock (${GITHUB_SERVER_URL:-https://github.com}/$REPO/actions/runs/${GITHUB_RUN_ID:-0})."
    echo "- **flake.lock:** only \`$INPUT\`'s own entries change."
    if [ "$auto" = true ]; then
      echo "- **Upstream:** every new commit on its main came from a PR that an admin approved or merged."
    else
      printf -- '- **Upstream:** %s.\n' "${why[@]:0:10}"
      [ "${#why[@]}" -le 10 ] || echo "- **Upstream:** and $((${#why[@]} - 10)) more like these (see the run)."
    fi
    case $lane in
      now) echo "- **Lane:** \`now\`: an admin labelled an upstream PR \`$NOW_LABEL\`." ;;
      window) echo "- **Lane:** \`window\`: an upstream PR is labelled \`$WINDOW_LABEL\` (a big change), so this waits for a quiet NAS." ;;
      *) echo "- **Lane:** \`asap\`, the default: it goes live once what it interrupts is idle." ;;
    esac
    echo
    if [ "$auto" = true ]; then
      echo "Merges itself (\`.github/workflows/app-bump.yml\`)."
    else
      echo "**Needs a review:** the upstream checks above did not all hold, so this one does not merge itself."
    fi
  } > "$STATE/body"

  git add flake.lock
  bot_id=$(api "users/$BOT_LOGIN" --jq .id)
  git -c user.name="$BOT_LOGIN" -c user.email="$bot_id+$BOT_LOGIN@users.noreply.github.com" commit -q -m "$title"
  commit=$(git rev-parse HEAD)
  if [ -n "${DRY_RUN:-}" ]; then
    note "Dry run: would push ${commit:0:7} to $branch and $([ "$auto" = true ] && echo merge it || echo 'leave it for a review'). PR text:"
    cat "$STATE/body"
    return
  fi
  # The token goes to git through a credential helper reading the environment, not the command line.
  # shellcheck disable=SC2016
  git -c credential.helper= \
    -c credential.helper='!f() { echo username=x-access-token; echo "password=$GH_TOKEN"; }; f' \
    push -q --force "https://github.com/$REPO.git" "HEAD:refs/heads/$branch"

  pr=$(api "repos/$REPO/pulls?state=open&head=${REPO%%/*}:$branch" --jq '.[0].number // empty')
  if [ -z "$pr" ]; then
    pr=$(api "repos/$REPO/pulls" -f title="$title" -f head="$branch" -f base="$base" -F body=@"$STATE/body" --jq .number)
  else
    api -X PATCH "repos/$REPO/pulls/$pr" -f title="$title" -F body=@"$STATE/body" > /dev/null
  fi
  # The lane label before the merge (asap, the default, needs none): deploy-request reads it from the
  # merged PR and trusts this App's labels as it trusts an admin's. Labels of another lane go.
  case $lane in now) want=$NOW_LABEL ;; window) want=$WINDOW_LABEL ;; *) want= ;; esac
  for l in "$NOW_LABEL" "$ASAP_LABEL" "$WINDOW_LABEL"; do
    [ "$l" = "$want" ] && continue
    api -X DELETE "repos/$REPO/issues/$pr/labels/$(jq -rn --arg l "$l" '$l | @uri')" > /dev/null 2>&1 || true
  done
  [ -z "$want" ] || api "repos/$REPO/issues/$pr/labels" -f "labels[]=$want" > /dev/null
  if [ "$auto" != true ]; then
    note "#$pr waits for a review"
    return
  fi
  if [ "$(api "repos/$REPO/commits/$base" --jq .sha)" != "$main_sha" ]; then
    note "$base moved during this run: #$pr stays open, the next run rebuilds it on the new $base"
    return
  fi
  # GitHub needs a moment after a push before the PR is mergeable.
  for try in 1 2 3 4 5 6; do
    if api -X PUT "repos/$REPO/pulls/$pr/merge" -f merge_method=merge -f sha="$commit" > /dev/null; then
      note "Merged #$pr"
      return
    fi
    [ "$try" = 6 ] || sleep 10
  done
  echo "::error::could not merge #$pr"
  exit 1
}

case $cmd in
  plan | lock | publish) "$cmd" ;;
  *)
    echo "usage: app-bump.sh plan|lock|publish" >&2
    exit 2
    ;;
esac

# By hand, from a scratch copy of the repository, with your own gh login:
#   export INPUT=archive-browser APP_REPO=zeratax/archive-browser REPO=zeratax/deployments \
#     STATE=$(mktemp -d) DRY_RUN=1 BOT_LOGIN='zx-auto-bump[bot]' APP_TOKEN=$(gh auth token)
#   bash .github/scripts/app-bump.sh plan && bash .github/scripts/app-bump.sh lock \
#     && bash .github/scripts/app-bump.sh publish
