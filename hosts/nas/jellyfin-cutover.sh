# Jellyfin: container -> native module (./jellyfin.nix), installed as `jellyfin-cutover`. As root:
#
#   jellyfin-cutover preflight        # read-only, any time
#   jellyfin-cutover window           # preflight, then the move (a few minutes without Jellyfin)
#   jellyfin-cutover verify           # after the move, read-only
#   jellyfin-cutover rollback --yes   # back to the container; what was watched since is lost
#
# `window` changes nothing in the container's directory: the way back is starting the container again,
# from any step. It goes on when the terminal is lost; its output is also in $LOG. No deploy can run
# meanwhile. STATE, STAMP, VERSION and LIBRARIES come from ./jellyfin.nix.
OLD=/volume2/docker/jellyfin/config
WATCHDOG=/volume2/docker/nas-watchdog/docker-compose.yml
API=http://127.0.0.1:8096
LOG=/var/log/jellyfin-cutover.log
STOPPED=0

note() { echo "-- $*"; }
die() {
  trap - ERR INT TERM
  echo "STOP: $*" >&2
  if [ "$STOPPED" = 1 ]; then echo "The container is stopped. Back to it: jellyfin-cutover rollback --yes" >&2; fi
  exit 1
}
trap 'die "a step failed (line $LINENO)"' ERR
trap 'die "interrupted"' INT TERM
set -E
[ "$(id -u)" = 0 ] || die "run as root"

# For what changes something: one at a time, no deploy in between, and a lost terminal is no end.
exclusive() {
  exec 9>/run/nas-auto-deploy.lock
  flock -n 9 || die "a deploy (or another jellyfin-cutover) is running, try again in a few minutes"
  trap '' HUP
  exec > >(exec 9>&-; trap '' INT TERM; tee -a "$LOG") 2>&1
  echo "===== $(date '+%F %T') $1"
}

sql() { sqlite3 "file:$1?mode=ro" ".timeout 10000" "$2"; }
counts() { sql "$1" "select 'users ' || (select count(*) from Users) || ', watch records ' || (select count(*) from UserData) || ', items ' || (select count(*) from BaseItems)"; }
# api <db> <path> [curl options]: with a key of that database, which is on no command line.
api() {
  local db=$1 path=$2 key
  shift 2
  key=$(sql "$db" 'select AccessToken from ApiKeys order by DateLastActivity desc limit 1')
  curl -fsS -m 60 -H @<(printf 'Authorization: MediaBrowser Token="%s"' "$key") "$@" "$API$path"
}
answers() { curl -fsS -m 5 "$API/System/Info/Public" 2>/dev/null | jq -e .StartupWizardCompleted >/dev/null; }
wait_up() {
  for _ in $(seq 90); do
    if answers; then return 0; fi
    sleep 2
  done
  return 1
}
running() { [ "$(docker inspect -f '{{.State.Running}}' jellyfin 2>/dev/null)" = true ]; }
nobody_watching() {
  local n
  n=$(jellyfin-streams "$OLD/data/jellyfin.db")
  [ "$n" = 0 ] || [ "${FORCE:-0}" = 1 ] || die "$n stream(s) running (FORCE=1 to go on anyway)"
}

preflight() {
  local p v l now outside
  note "preflight (changes nothing)"
  [ ! -e "$STAMP" ] || die "$STAMP exists: the move is done already"
  for p in /volume1 /volume2; do mountpoint -q "$p" || die "$p is not mounted"; done
  id jellyfin >/dev/null || die "no user jellyfin: is the release with jellyfin.nix running?"
  running || die "the container is not running"
  answers || die "the container does not answer"
  v=$(curl -fsS -m 5 "$API/System/Info/Public" | jq -r .Version)
  [[ $v == "$VERSION" || $v == "$VERSION".* ]] || die "the container is version $v, the native one $VERSION"
  [ ! -e "$STATE/config" ] || die "$STATE/config exists: left by an earlier try? jellyfin-cutover rollback --yes moves it away"
  # The native one sees LIBRARIES only.
  for p in "${LIBRARIES[@]}"; do [ -d "$p" ] || die "$p is missing"; done
  while IFS= read -r l; do
    [ -n "$l" ] || continue
    for p in "${LIBRARIES[@]}"; do
      [[ $l/ != "/data/${p##*/}/"* ]] || continue 2
    done
    [[ $l == /config/* ]] || die "Jellyfin has a library at $l, which jellyfin.nix does not pass through"
  done < <(api "$OLD/data/jellyfin.db" /Library/VirtualFolders | jq -r '.[].Locations[]')
  outside=$(find "${LIBRARIES[@]}" -xdev -type l | wc -l)
  [ "$outside" = 0 ] || echo "WARN: $outside symlinks in the libraries; those leading out of them will not work" >&2
  nobody_watching
  now=$(counts "$OLD/data/jellyfin.db")
  note "preflight OK: $now"
}

# watchdog <sed expression> <what the line must match after it>: nas-watchdog's list of containers
# that have to run. It only sends pushes, so a failure here is no reason to stop.
watchdog() {
  [ -f "$WATCHDOG" ] || return 0
  sed -i "$1" "$WATCHDOG"
  if ! grep -Eq "$2" "$WATCHDOG" || ! docker compose -f "$WATCHDOG" up -d </dev/null >/dev/null 2>&1 9>&-; then
    echo "WARN: nas-watchdog's list is not changed, it will push about the container: see CRITICAL_CONTAINERS in $WATCHDOG" >&2
  fi
}

window() {
  local t0 old new
  exclusive window
  preflight
  note "1. access to the libraries (Jellyfin keeps running, this takes a few minutes)"
  jellyfin-library-acl
  nobody_watching
  note "2. stop the container"
  watchdog 's/\(CRITICAL_CONTAINERS: *\)jellyfin,/\1/' 'CRITICAL_CONTAINERS: *[^j]'
  STOPPED=1
  t0=$(date +%s)
  docker update --restart=no jellyfin >/dev/null
  docker stop -t 90 jellyfin >/dev/null
  note "3. copy its state (shares the disk space with the original)"
  install -d -o jellyfin -g jellyfin -m 0700 "$STATE" "$STATE/cache"
  cp -a --reflink=auto "$OLD" "$STATE/config"
  # Not carried over: logs, plugin scratch files, the databases of 10.10 and older. The cache starts empty.
  rm -rf "$STATE/config/log" "$STATE/config/temp" "$STATE/config/data"/library.db* "$STATE/config/data/jellyfin.db.backup2"
  # Caddy comes from loopback now, no longer through docker's gateway.
  sed -i '/<KnownProxies>/,/<\/KnownProxies>/{s#<string>172\.20\.0\.1</string>#<string>127.0.0.1</string><string>::1</string>#}' "$STATE/config/config/network.xml"
  grep -q '<string>127.0.0.1</string>' "$STATE/config/config/network.xml" || die "network.xml: the proxy address was not found"
  [ "$(sql "$STATE/config/data/jellyfin.db" 'pragma quick_check')" = ok ] || die "the copied database is damaged"
  old=$(counts "$OLD/data/jellyfin.db")
  new=$(counts "$STATE/config/data/jellyfin.db")
  [ "$old" = "$new" ] || die "the copy differs: $old / $new"
  echo "$VERSION" >"$STATE/version"
  chown -R jellyfin:jellyfin "$STATE"
  chmod 0700 "$STATE/config"
  note "4. start the native Jellyfin"
  if running; then die "something started the container again"; fi
  touch "$STAMP"
  systemctl start jellyfin.service
  wait_up || die "it does not answer: journalctl -u jellyfin"
  note "without Jellyfin for $(($(date +%s) - t0)) s"
  verify
  note "done. The container and its data stay as they are."
}

verify() {
  local db=$STATE/config/data/jellyfin.db plugins bad id pid now code got
  note "verify"
  [ -e "$STAMP" ] || die "not moved yet"
  systemctl is-active --quiet jellyfin.service || die "jellyfin.service is not running"
  wait_up || die "it does not answer"
  pid=$(systemctl show -p MainPID --value jellyfin.service)
  [ "$(stat -c %U "/proc/$pid")" = jellyfin ] || die "it does not run as user jellyfin"
  plugins=$(api "$db" /Plugins)
  bad=$(jq -r '[.[] | select(.Status != "Active" and .Status != "Superseded") | "\(.Name) \(.Status)"] | join(", ")' <<<"$plugins")
  [ -z "$bad" ] || echo "WARN: plugins not active: $bad"
  now=$(counts "$db")
  echo "   $now, $(jq '[.[] | select(.Status == "Active")] | length' <<<"$plugins") plugins active"
  # One film: read it, then convert its beginning (with the iGPU where encoding.xml says so).
  id=$(api "$db" '/Items?IncludeItemTypes=Movie,Episode&Recursive=true&Limit=1&LocationTypes=FileSystem' | jq -r '.Items[0].Id // empty')
  [ -n "$id" ] || die "no film or episode found"
  code=$(api "$db" "/Videos/$id/stream?static=true" -r 0-999 -o /dev/null -w '%{http_code} %{size_download}')
  [ "$code" = "206 1000" ] || die "cannot read a video ($code)"
  got=$( (api "$db" "/Videos/$id/stream.ts?static=false&videoCodec=h264&audioCodec=aac&videoBitRate=2000000&maxWidth=640" 2>/dev/null || true) | head -c 200000 | wc -c)
  [ "$got" -ge 100000 ] || die "converting a video gave only $got bytes: see $STATE/config/log"
  echo "   reading and converting a video work"
  # Seen from inside the service, as its user: every library is there.
  for p in "${LIBRARIES[@]}"; do
    nsenter -t "$pid" -m --wd=/ setpriv --reuid=jellyfin --regid=jellyfin --groups=admin -- test -w "/data/${p##*/}" || die "the service does not see /data/${p##*/}"
  done
  echo "   all ${#LIBRARIES[@]} libraries are there"
}

rollback() {
  [ "${1:-}" = --yes ] || die "rollback --yes: what was watched since the move is lost"
  exclusive rollback
  rm -f "$STAMP"
  systemctl stop jellyfin.service || true
  if systemctl is-active --quiet jellyfin.service; then die "jellyfin.service does not stop"; fi
  if [ -e "$STATE/config" ]; then
    local keep
    keep=$STATE/undone-$(date +%Y%m%d-%H%M%S)
    mv "$STATE/config" "$keep"
    note "the native state is in $keep (delete it when nobody needs it)"
  fi
  docker update --restart=unless-stopped jellyfin >/dev/null
  docker start jellyfin >/dev/null
  if [ -f "$WATCHDOG" ] && ! grep -q 'CRITICAL_CONTAINERS: *jellyfin,' "$WATCHDOG"; then
    watchdog 's/\(CRITICAL_CONTAINERS: *\)/\1jellyfin,/' 'CRITICAL_CONTAINERS: *jellyfin,'
  fi
  wait_up || die "the container does not answer: docker logs jellyfin"
  note "back on the container"
}

case "${1:-}" in
  preflight | window | verify) "$1" ;;
  rollback) rollback "${2:-}" ;;
  *) echo "jellyfin-cutover preflight | window | verify | rollback --yes" >&2; exit 2 ;;
esac
