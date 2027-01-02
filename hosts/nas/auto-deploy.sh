# nas-auto-deploy, the deployer (auto-deploy.nix puts its settings above this line, and runs it every
# 2 min). Merging decides what goes live, a deployment request's lane only when. Design and statuses:
# AUTO-DEPLOY.md.
#
#   1. GitHub: the deployment requests for the environment (a conditional request: an unchanged list
#      costs nothing against the rate limit). A request is pending until it has a final status.
#   2. FlakeHub: the newest release of main. Requests whose commit it contains are covered by it;
#      their lane decides, now over window over asap: a change merged for the window holds the
#      release it is in, unless someone asked for now.
#   3. Holds: a hard lock (any lane), a running system that is no release (a hand deploy), what the
#      release interrupts still in use (asap), or anything in use in the last quiet minutes (window).
#   4. dry-activate reports what it would do; switch switches, checks and rolls back.
#
# Every step reports to the requests as a deployment status, and posts it only when it changed.

state=/var/lib/nas-auto-deploy
now=$(date +%s)
flake_name=${flake_ref%/*}
flake_version=${flake_ref##*/}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$state/status" "$state/done" "$state/contains" "$state/resolved"

notify() { "$notify_cmd" "NAS deploy: $1" "$2" || true; }
# notify_once KEY TITLE MESSAGE VALUE: push only when VALUE differs from the one pushed last for KEY.
notify_once() {
  if [ "$(cat "$state/$1" 2> /dev/null)" != "$4" ]; then
    notify "$2" "$3"
    printf '%s\n' "$4" > "$state/$1"
  fi
}
lane_rank() {
  case $1 in
    now) echo 3 ;;
    window) echo 2 ;;
    asap) echo 1 ;;
    *) echo 0 ;;
  esac
}

# --- GitHub ---------------------------------------------------------------------------------------

token=""
gh_code=000
gh_extra=()
# gh_req METHOD PATH OUTFILE [JSON]: one API call, sets gh_code (000: no answer). The token reaches
# curl on stdin, never on a command line.
gh_req() {
  local args=(--silent --show-error --connect-timeout 10 --max-time 60
    --retry 3 --retry-delay 2 --retry-all-errors --config -
    --request "$1" --output "$3" --write-out '%{http_code}'
    --header 'Accept: application/vnd.github+json'
    --header 'X-GitHub-Api-Version: 2022-11-28')
  if [ -n "${4-}" ]; then
    args+=(--header 'Content-Type: application/json' --data "$4")
  fi
  gh_code=$(printf 'header = "Authorization: Bearer %s"\n' "$token" \
    | curl "${args[@]}" "${gh_extra[@]}" "$api$2") || gh_code=000
}

# post_status ID STATE DESCRIPTION: a deployment status, unless it is the one posted last.
post_status() {
  local id=$1 st=$2 desc=${3:0:140} key body
  key="$st $desc"
  if [ "$(cat "$state/status/$id" 2> /dev/null)" = "$key" ]; then
    return 0
  fi
  body=$(jq -nc --arg state "$st" --arg description "$desc" \
    '{state: $state, description: $description, auto_inactive: true}')
  gh_req POST "/repos/$repo/deployments/$id/statuses" "$tmp/post" "$body"
  if [ "$gh_code" != 201 ]; then
    echo "request $id: posting '$st' failed (HTTP $gh_code)" >&2
    return 1
  fi
  printf '%s\n' "$key" > "$state/status/$id"
  echo "request $id: $st: $desc"
}

# finish ID STATE DESCRIPTION: a final status; the request is done once GitHub has it.
finish() {
  if post_status "$1" "$2" "$3"; then
    echo "$2" > "$state/done/$1"
  fi
}

# queue REASON ENTRY...: "waiting for: REASON" on each request.
queue() {
  local reason=$1 entry
  shift
  for entry in "$@"; do
    post_status "${entry%% *}" queued "waiting for: $reason" || true
  done
}

# finish_all STATE DESCRIPTION ENTRY...
finish_all() {
  local st=$1 desc=$2 entry
  shift 2
  for entry in "$@"; do
    finish "${entry%% *}" "$st" "$desc"
  done
}

# contains SHA REV: yes when release commit REV contains SHA, later when SHA is newer, no when SHA is
# not on main, unknown when GitHub did not say. Two fixed commits: the answer is kept.
contains() {
  local f="$state/contains/$1-$2" r
  if [ -s "$f" ]; then
    cat "$f"
    return 0
  fi
  if [ "$1" = "$2" ]; then
    r=yes
  else
    gh_req GET "/repos/$repo/compare/$1...$2?per_page=1" "$tmp/compare"
    case $gh_code in
      200)
        case $(jq -r '.status // ""' "$tmp/compare") in
          ahead | identical) r=yes ;;
          behind) r=later ;;
          diverged) r=no ;;
          *) r=unknown ;;
        esac
        ;;
      404 | 422) r=no ;;
      *) r=unknown ;;
    esac
  fi
  if [ "$r" != unknown ]; then
    echo "$r" > "$f"
  fi
  echo "$r"
}

# --- FlakeHub -------------------------------------------------------------------------------------

# resolve VERSION: the system path of a release (kept: a release never changes). Prints nothing and
# fails for a release that does not resolve to a system of this host.
resolve() {
  local f="$state/resolved/$1" path
  if [ -e "$f" ]; then
    path=$(cat "$f")
    [ "$path" != none ] || return 1
    printf '%s\n' "$path"
    return 0
  fi
  if ! path=$(fh resolve "$flake_name/=$1#$attr"); then
    return 1
  fi
  case $path in
    /nix/store/*-nixos-system-"$host"-*) ;;
    *)
      echo "release $1 resolves to no $host system: '$path'" >&2
      echo none > "$f"
      return 1
      ;;
  esac
  printf '%s\n' "$path" > "$f"
  printf '%s\n' "$path"
}

generation_of() {
  local link
  for link in /nix/var/nix/profiles/system-*-link; do
    if [ "$(readlink -f "$link")" = "$1" ]; then
      link=${link#/nix/var/nix/profiles/system-}
      echo "${link%-link}"
    fi
  done | sort -n | tail -n 1
}

# list_releases: fills `releases`, newest first: "VERSION REVISION COMMIT_COUNT". Fails when FlakeHub
# does not answer. Asked once per run.
releases=()
releases_known=false
list_releases() {
  $releases_known && return 0
  fh list releases "$flake_name" --json > "$tmp/releases" 2> "$tmp/fh-error" || return 1
  mapfile -t releases < <(jq -r --arg v "$flake_version" --argjson n "$lookback" '
    if type == "array" then . else [] end
    | map(select(.simplified_version == $v or (.simplified_version | startswith($v + "."))))
    | map(select(.revision | test("^[0-9a-f]{40}$")))
    | sort_by(.commit_count // 0) | reverse | .[:$n][]
    | "\(.simplified_version) \(.revision) \(.commit_count // 0)"' "$tmp/releases" 2> /dev/null || true)
  releases_known=true
}

# --- what runs, for the dashboard -----------------------------------------------------------------

# $state/running.json: the running system, the release it is, and that release's commit. The system
# itself can't know its commit: a release that changes nothing would be another system, and a hand deploy
# would never be the release it was merged as. Nothing here may stop a deploy.

# change_id GITDIR COMMIT: the change ID jj shows. jj writes it into the commits it makes; for others,
# GitHub's merges among them, it is the last 16 bytes of the commit's ID with their bits in reverse.
change_id() {
  local id
  id=$(git -C "$1" cat-file commit "$2" | sed -n '/^$/q; s/^change-id \([k-z]*\)$/\1/p')
  if [ -z "$id" ]; then
    id=$(rev <<< "${2:8}" | tr 0-9a-f zrvnxptlyqumwosk)
  fi
  printf '%s\n' "$id"
}

# commit_json GITDIR COMMIT
commit_json() {
  jq -nc --arg id "$2" --arg change "$(change_id "$1" "$2")" \
    --arg title "$(git -C "$1" log -1 --format=%s "$2")" --argjson at "$(git -C "$1" log -1 --format=%ct "$2")" \
    '{id: $id, change: $change, title: $title, at: $at}'
}

# describe REV: the commit, and for a merge what it merged, as JSON. From the public repository, without
# the token and without any files.
describe() {
  local dir=$tmp/commits.git merged=null
  git init --quiet --bare "$dir" || return 1
  GIT_TERMINAL_PROMPT=0 timeout 60 git -C "$dir" fetch --quiet --depth=2 --filter=tree:0 "$web/$repo" "$1" || return 1
  if git -C "$dir" rev-parse --quiet --verify "$1^2" > /dev/null; then
    merged=$(commit_json "$dir" "$(git -C "$dir" rev-parse "$1^2")") || return 1
  fi
  commit_json "$dir" "$1" | jq -c --argjson merged "$merged" '{commit: ., merged: $merged}'
}

# record SYSTEM VERSION REV: VERSION and REV are empty for a hand deploy.
record() {
  local since link details='{}'
  if [ "$(jq -r '"\(.system) \(.rev)"' "$state/running.json" 2> /dev/null)" = "$1 $3" ]; then
    jq -e '.rev == "" or .commit != null' "$state/running.json" > /dev/null && return 0
    since=$(jq .since "$state/running.json")
  elif [ "$(jq -r .system "$state/running.json" 2> /dev/null)" = "$1" ]; then
    since=$now # the same system, now also as a later release
  else
    link=/nix/var/nix/profiles/system-$(generation_of "$1")-link
    since=$(stat -c %Y "$link" 2> /dev/null || echo "$now")
  fi
  if [ -n "$3" ] && ! details=$(describe "$3"); then
    echo "no details of commit ${3:0:7} from $web/$repo; trying again next time" >&2
    details='{}'
  fi
  jq -n --arg system "$1" --arg version "$2" --arg rev "$3" --argjson since "$since" --arg url "$web/$repo" \
    --argjson details "$details" \
    '{system: $system, version: $version, rev: $rev, since: $since, url: $url} + $details' > "$state/running.json.new" \
    && mv "$state/running.json.new" "$state/running.json"
}

# record_running: find out which release runs, unless that is known.
record_running() {
  local system entry v r known
  system=$(readlink -f /run/current-system)
  known=$(jq -r --arg s "$system" 'select(.system == $s and .rev != "") | "\(.version) \(.rev)"' "$state/running.json" 2> /dev/null || true)
  if [ -n "$known" ]; then
    read -r v r <<< "$known"
    record "$system" "$v" "$r"
    return
  fi
  list_releases && [ ${#releases[@]} -gt 0 ] || return 0
  for entry in "${releases[@]}"; do
    read -r v r _ <<< "$entry"
    if [ "$(resolve "$v" 2> /dev/null)" = "$system" ]; then
      record "$system" "$v" "$r"
      return
    fi
  done
  # Only when FlakeHub resolves at all: no answer is no hand deploy.
  read -r v _ <<< "${releases[0]}"
  if resolve "$v" > /dev/null 2>&1; then
    record "$system" "" ""
  fi
}

# --- in-use checks --------------------------------------------------------------------------------

interrupted=()
# matches PATTERNS: whether a unit the release restarts or stops matches one of the (space-separated)
# glob patterns.
matches() {
  local pats p u
  read -ra pats <<< "$1"
  for p in "${pats[@]}"; do
    for u in "${interrupted[@]}"; do
      # shellcheck disable=SC2053 # $p is a glob on purpose
      if [[ $u == $p ]]; then
        return 0
      fi
    done
  done
  return 1
}

# in_use LANE: fills in_use with the descriptions of the checks that apply to LANE and are in use.
# A check exits 0 when idle and 1 when in use; anything else counts as in use too.
in_use=()
check_in_use() {
  local lane=$1 name window_only exe description patterns rc out
  in_use=()
  [ "$lane" != now ] || return 0
  while IFS=$'\t' read -r name window_only exe description patterns; do
    [ -n "$name" ] || continue
    if [ "$lane" = asap ] && { [ "$window_only" = 1 ] || ! matches "$patterns"; }; then
      continue
    fi
    rc=0
    out=$(timeout 60 "$exe" 2>&1) || rc=$?
    if [ "$rc" -ne 0 ]; then
      if [ "$rc" -ne 1 ]; then
        out="check failed (exit $rc) $out"
      fi
      echo "in use: $name: $description ($(head -n 1 <<< "$out"))"
      in_use+=("$description")
    fi
  done < "$checks_file"
}

# --- 0. one deploy at a time ----------------------------------------------------------------------

# A manual deploy can take the same lock: flock /run/nas-auto-deploy.lock switch-to-configuration ...
exec 9> /run/nas-auto-deploy.lock
if ! flock -n 9; then
  echo "another deploy holds the lock"
  exit 0
fi
if pgrep -f 'bin/switch-to-configuration' > /dev/null; then
  echo "a switch is already running"
  exit 0
fi

# --- 1. the requests ------------------------------------------------------------------------------

token=$(tr -d '\r\n' < "$token_file" 2> /dev/null || true)
if [ -z "$token" ]; then
  notify_once token-warned "GitHub token missing" \
    "$token_file is empty or unreadable, so the NAS sees no deployment requests." missing
  exit 0
fi

etag=$(cat "$state/deployments.etag" 2> /dev/null || true)
gh_extra=(--dump-header "$tmp/headers")
if [ -n "$etag" ] && [ -s "$state/deployments.json" ]; then
  gh_extra+=(--header "If-None-Match: $etag")
fi
gh_req GET "/repos/$repo/deployments?environment=$environment&per_page=100" "$tmp/deployments"
gh_extra=()
case $gh_code in
  200)
    if ! jq -e 'type == "array"' "$tmp/deployments" > /dev/null 2>&1; then
      echo "GitHub sent no list of deployments" >&2
      exit 1
    fi
    mv "$tmp/deployments" "$state/deployments.json"
    tr -d '\r' < "$tmp/headers" | sed -n 's/^etag: *//Ip' | tail -n 1 > "$state/deployments.etag"
    ;;
  304) ;;
  401 | 403 | 404)
    notify_once token-warned "GitHub refuses the token" \
      "GET deployments of $repo answered $gh_code: the token in $token_file needs deployments read/write." "$gh_code"
    exit 0
    ;;
  *)
    echo "GitHub answered $gh_code for the deployments; trying again next time"
    exit 0
    ;;
esac
rm -f "$state/token-warned"

# Requests made by a trusted creator, recent enough and not done. Each: "ID SHA CREATED LANE PRS".
pending=()
cutoff=$((now - max_age_days * 86400))
while IFS=$'\t' read -r id sha created lane prs; do
  [ -e "$state/done/$id" ] && continue
  if [ ! -e "$state/status/$id" ]; then
    # First sight (or a lost state directory): take over the status GitHub already has.
    gh_req GET "/repos/$repo/deployments/$id/statuses?per_page=1" "$tmp/statuses"
    [ "$gh_code" = 200 ] || continue
    last=$(jq -r '.[0] // empty | "\(.state) \(.description // "")"' "$tmp/statuses")
    case ${last%% *} in
      success | failure | error | inactive)
        echo "${last%% *}" > "$state/done/$id"
        continue
        ;;
    esac
    printf '%s\n' "$last" > "$state/status/$id"
  fi
  pending+=("$id $sha $created $lane $prs")
done < <(jq -r --argjson creators "$creators_json" --argjson cutoff "$cutoff" '
  .[]
  | (.payload | if type == "object" then . else {} end) as $p
  | select(.sha | test("^[0-9a-f]{40}$"))
  | select((.created_at | fromdateiso8601) >= $cutoff)
  | select(($creators | length) == 0 or ((.creator.login // "") as $c | $creators | any(. == $c)))
  | [ (.id | tostring), .sha, (.created_at | fromdateiso8601 | tostring),
      (if $p.lane == "now" or $p.lane == "asap" then $p.lane else "window" end),
      ($p.prs // [] | if type == "array" then . else [] end
        | map(tostring | select(test("^[0-9]+$"))) | join(",") | if . == "" then "-" else . end) ]
  | @tsv' "$state/deployments.json")

record_running || true

if [ ${#pending[@]} -eq 0 ]; then
  rm -f "$state/busy-at" "$state/asap-since"
  exit 0
fi

# --- 2. hard locks hold every lane ----------------------------------------------------------------

for unit in "${busy_units[@]}"; do
  case "$(systemctl show -P ActiveState "$unit" 2> /dev/null || true)" in
    active | activating | reloading | deactivating)
      echo "$unit is running, trying again next time"
      queue "$unit (hard lock)" "${pending[@]}"
      exit 0
      ;;
  esac
done

# --- 3. the release -------------------------------------------------------------------------------

if ! list_releases; then
  cat "$tmp/fh-error" >&2
  notify_once login-warned "FlakeHub login needed" \
    "fh list releases failed (expired or missing login?). As root: determinate-nixd login" failed
  queue "FlakeHub (no answer; login?)" "${pending[@]}"
  exit 0
fi
if [ ${#releases[@]} -eq 0 ]; then
  queue "the first release of main" "${pending[@]}"
  exit 0
fi
read -r new_version new_rev new_count <<< "${releases[0]}"
if ! new=$(resolve "$new_version"); then
  notify_once login-warned "FlakeHub login needed" \
    "fh resolve of $new_version failed (expired or missing login?). As root: determinate-nixd login" failed
  queue "FlakeHub (cannot resolve $new_version)" "${pending[@]}"
  exit 0
fi
rm -f "$state/login-warned"

# Is the running system a release? Only releases that resolve are compared, so a FlakeHub that
# just answered decides, not a transient error.
cur=$(readlink -f /run/current-system)
cur_version=""
cur_count=0
for entry in "${releases[@]}"; do
  read -r v _ c <<< "$entry"
  if p=$(resolve "$v" 2> /dev/null) && [ "$p" = "$cur" ]; then
    cur_version=$v
    cur_count=$c
    break
  fi
done

covered=()
for entry in "${pending[@]}"; do
  read -r id sha _ <<< "$entry"
  case $(contains "$sha" "$new_rev") in
    yes) covered+=("$entry") ;;
    later) queue "the release of ${sha:0:7} (CI; newest is $new_version)" "$entry" ;;
    no) finish "$id" failure "${sha:0:7} is not on main (newest release: $new_version)" ;;
    *) queue "GitHub to compare ${sha:0:7} with $new_version" "$entry" ;;
  esac
done
[ ${#covered[@]} -gt 0 ] || exit 0

# The lane of the covered requests (now over window over asap), and their PRs.
lane=
now_since_activation=false
activated=$(stat -c %Y /run/current-system)
pr_numbers=""
for entry in "${covered[@]}"; do
  read -r _ _ created l p <<< "$entry"
  if [ "$(lane_rank "$l")" -gt "$(lane_rank "$lane")" ]; then
    lane=$l
  fi
  if [ "$l" = now ] && [ "$created" -ge "$activated" ]; then
    now_since_activation=true
  fi
  if [ "$p" != - ]; then
    pr_numbers="$pr_numbers,$p"
  fi
done
prs=""
for n in $(tr ',' '\n' <<< "$pr_numbers" | sed '/^$/d' | sort -un); do
  prs="${prs:+$prs }$web/$repo/pull/$n"
done
echo "release $new_version ($new) covers ${#covered[@]} request(s), lane $lane${prs:+: $prs}"

if [ "$new" = "$cur" ]; then
  record "$new" "$new_version" "$new_rev" || true
  finish_all success "running $new_version" "${covered[@]}"
  exit 0
fi
if [ -n "$cur_version" ] && [ "$cur_count" -gt "$new_count" ]; then
  finish_all success "running $cur_version (newer than $new_version)" "${covered[@]}"
  exit 0
fi
# A release that was refused or rolled back stays refused; a newer one is checked anew.
if [ -s "$state/refused" ] && [ "$(head -n 1 "$state/refused")" = "$new" ]; then
  finish_all failure "$new_version: $(sed -n 2p "$state/refused")" "${covered[@]}"
  exit 0
fi

# A hand deploy holds every lane: main would drop it. Until a release is that system, or an admin
# asks for `now` after it was activated.
if [ -z "$cur_version" ]; then
  if [ "$lane" = now ] && $now_since_activation; then
    echo "the running system is no release; a later /deploy now replaces it"
  else
    gen=$(generation_of "$cur")
    queue "hand deploy (gen ${gen:-?}) is running, no release; main would drop it. Merge it or /deploy now" \
      "${covered[@]}"
    notify_once hand-deploy "deploys on hold" \
      "The NAS runs a hand deploy (generation ${gen:-?}) that is no release of main, so $new_version would drop it. Merge it, or comment /deploy now on the PR. ${prs}" \
      "$cur $new"
    exit 0
  fi
fi
rm -f "$state/hand-deploy"

# Substitute only: a closure that is not in the cache fails here instead of building on the box.
if ! nix-store --realise --option max-jobs 0 "$new" > /dev/null 2> "$tmp/realise"; then
  tail -n 5 "$tmp/realise" >&2
  queue "$new_version in the binary cache" "${covered[@]}"
  notify_once realise-warned "release not in the cache" \
    "Substituting $new_version failed: $(tail -c 300 "$tmp/realise")" "$new"
  exit 0
fi
rm -f "$state/realise-warned"

diff=$(nix --extra-experimental-features nix-command store diff-closures "$cur" "$new" 2>&1 || true)
printf '%s\n' "$diff"
migrating=$(printf '%s\n' "$diff" | grep -E "$migrating_re" | cut -d: -f1 | sort -u | paste -sd, || true)
stateful=$(printf '%s\n' "$diff" | grep -E "$stateful_re" | cut -d: -f1 | sort -u | paste -sd, || true)
if [ -n "$stateful" ]; then
  printf '%s\n%s\n' "$new" "needs a person (dump first): $stateful" > "$state/refused"
  finish_all failure "$new_version needs a person (dump first): $stateful" "${covered[@]}"
  notify "manual deploy needed" \
    "$new_version changes packages that need a person (dump first): $stateful. ${prs}"
  exit 0
fi

# What the release interrupts: the units a switch would restart or stop.
if ! "$new/bin/switch-to-configuration" dry-activate > "$tmp/dry" 2>&1; then
  cat "$tmp/dry" >&2
  queue "dry-activate of $new_version (it failed)" "${covered[@]}"
  notify_once dry-failed "dry-activate failed" \
    "dry-activate of $new_version failed. Log: journalctl -u nas-auto-deploy" "$new"
  exit 0
fi
units_of() { sed -n "s/^would $1 the following $2: //p" "$tmp/dry" | tr ',' '\n' | sed 's/^ *//; /^$/d'; }
mapfile -t interrupted < <({ units_of restart units && units_of stop units; } | sort -u)
mapfile -t interrupted_user < <({ units_of restart 'user units' && units_of stop 'user units'; } | sort -u)
if ! cmp -s "$tmp/dry" "$state/dry-last"; then
  cat "$tmp/dry"
  cp "$tmp/dry" "$state/dry-last"
fi
changes="interrupts ${interrupted[*]:-nothing}"
if [ ${#interrupted_user[@]} -gt 0 ]; then
  changes="$changes; user units ${interrupted_user[*]}"
fi
echo "$changes"

# --- 4. the lane ----------------------------------------------------------------------------------

check_in_use "$lane"
if [ "$lane" = window ]; then
  if [ ${#in_use[@]} -gt 0 ] || [ ! -s "$state/busy-at" ]; then
    echo "$now" > "$state/busy-at"
  fi
  quiet=$(((now - $(cat "$state/busy-at")) / 60))
fi
if [ ${#in_use[@]} -gt 0 ]; then
  reason=$(printf '%s, ' "${in_use[@]}")
  reason=${reason%, }
  queue "$reason" "${covered[@]}"
  if [ "$lane" = asap ]; then
    if [ "$(head -n 1 "$state/asap-since" 2> /dev/null)" != "$new" ]; then
      printf '%s\n%s\n' "$new" "$now" > "$state/asap-since"
    fi
    waited=$(((now - $(sed -n 2p "$state/asap-since")) / 60))
    if [ "$waited" -ge "$asap_warn_minutes" ]; then
      notify_once asap-warned "an asap deploy waits" \
        "$new_version has waited $waited min for: $reason. Comment /deploy now on the PR to go ahead. ${prs}" "$new"
    fi
  fi
  exit 0
fi
if [ "$lane" = window ] && [ "$quiet" -lt "$quiet_minutes" ]; then
  queue "the window (everything idle for $quiet_minutes min)" "${covered[@]}"
  exit 0
fi
rm -f "$state/busy-at" "$state/asap-since"

if [ "$action" = dry-activate ]; then
  finish_all inactive "dry run: would switch to $new_version now ($lane); $changes" "${covered[@]}"
  notify_once dry-run-seen "dry run" \
    "Would switch to $new_version now ($lane lane); $changes. Log: journalctl -u nas-auto-deploy. ${prs}" "$new"
  exit 0
fi

# --- 5. switch, check, roll back ------------------------------------------------------------------

for entry in "${covered[@]}"; do
  post_status "${entry%% *}" in_progress "switching to $new_version ($lane)" || true
done
nix-env --profile /nix/var/nix/profiles/system --set "$new"
rc=0
"$new/bin/switch-to-configuration" switch || rc=$?
# Let the restarts the switch queued finish before judging (this unit's own start job stays).
for _ in $(seq 120); do
  [ -z "$(systemctl list-jobs --no-legend | grep -v ' nas-auto-deploy\.service ' || true)" ] && break
  sleep 1
done
problem=""
systemctl is-active --quiet sshd.service || problem="${problem:+$problem; }sshd is not active"
ip -4 -o addr show dev "$health_interface" | grep -q ' inet ' \
  || problem="${problem:+$problem; }$health_interface has no IPv4 address"

# A unit failed, but the box is reachable and a database may be migrated already: the old version could
# not read it. Stay on the new release and ask for a person.
if [ -z "$problem" ] && [ "$rc" -ne 0 ] && [ -n "$migrating" ]; then
  record "$new" "$new_version" "$new_rev" || true
  failed=$(systemctl list-units --failed --plain --no-legend | cut -d' ' -f1 | paste -sd' ')
  finish_all failure "running $new_version, but the switch exited $rc; not rolled back ($migrating may have migrated)" \
    "${covered[@]}"
  notify "switched with errors" \
    "$new_version is running, but the switch exited $rc. Not rolled back, because $migrating may have migrated its database. Failed units: ${failed:-none} ${prs}"
  exit 0
fi
[ "$rc" -eq 0 ] || problem="${problem:+$problem; }switch-to-configuration exited $rc"

if [ -n "$problem" ]; then
  nix-env --profile /nix/var/nix/profiles/system --set "$cur"
  "$cur/bin/switch-to-configuration" switch || true
  printf '%s\n%s\n' "$new" "rolled back: $problem" > "$state/refused"
  failed=$(systemctl list-units --failed --plain --no-legend | cut -d' ' -f1 | tr '\n' ' ')
  finish_all failure "rolled back: $problem" "${covered[@]}"
  notify "rolled back" "$new_version: $problem. Back on $(basename "$cur"); failed units: $failed ${prs}"
  exit 0
fi

record "$new" "$new_version" "$new_rev" || true
finish_all success "switched to $new_version ($lane)" "${covered[@]}"
msg="Now on $new_version ($lane lane)."
if [ "$(readlink -f "$cur/kernel")" != "$(readlink -f "$new/kernel")" ]; then
  msg="$msg The kernel changed: reboot when convenient."
fi
notify "switched" "$msg ${prs}"
