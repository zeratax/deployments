# archive-dev: a test server of a checkout of archive-browser, on its own copy of the live database.
# Packaged by archive-browser.nix, for its VM.
usage() {
  cat <<'USAGE'
archive-dev start [folder] [--fresh]   start (or restart) the test server of this checkout and print its address
archive-dev stop [folder]              stop it; its database stays for the next start
archive-dev rm [folder]                stop it and delete its database
archive-dev list                       all of them

folder: the checkout, or a jj workspace of it (default: the one you are in).
--fresh: throw its database away and begin again with today's copy of the live one.
It reloads when files change, and stops by itself after 4 hours.
USAGE
}

base=$HOME/.cache/archive-dev # one folder per server, named after its port
source=/home/pi/archive-db
main=/home/pi/archive-browser # its flake is the dev shell of every server
hours=4                       # a running server keeps the VM awake and holds deploys that restart it
export XDG_RUNTIME_DIR=${XDG_RUNTIME_DIR:-/run/user/$(id -u)}

die() {
  echo "archive-dev: $*" >&2
  exit 1
}
running() { systemctl --user is-active --quiet "archive-dev-$1-api" "archive-dev-$1-ui"; }
halt() {
  systemctl --user stop "archive-dev-$1-api" "archive-dev-$1-ui" 2>/dev/null || true
  systemctl --user reset-failed "archive-dev-$1-api" "archive-dev-$1-ui" 2>/dev/null || true
}
address() { echo "https://archive-$1.dev.internal.abdinghoff.org"; }

cmd=${1:-}
[ $# -eq 0 ] || shift
fresh='' folder=''
for arg in "$@"; do
  case $arg in
    --fresh) fresh=1 ;;
    -*) usage >&2; exit 2 ;;
    *) folder=$arg ;;
  esac
done
mkdir -p "$base"

if [ "$cmd" = list ]; then
  for at in "$base"/*/; do
    [ -e "$at/folder" ] || continue
    port=$(basename "$at")
    state=stopped
    ! running "$port" || state=running
    echo "$state  $(address "$port")  $(cat "$at/folder")"
  done
  exit 0
fi
case $cmd in
  start | stop | rm) ;;
  *) usage >&2; exit 2 ;;
esac

folder=$(realpath -- "${folder:-$PWD}")
while [ ! -e "$folder/backend/main.py" ] || [ ! -e "$folder/frontend/package.json" ]; do
  [ "$folder" != / ] || die "not in a checkout of archive-browser"
  folder=$(dirname "$folder")
done

exec 9>"$base/lock"
flock 9
port=''
for at in "$base"/*/; do
  if [ "$(cat "$at/folder" 2>/dev/null)" = "$folder" ]; then port=$(basename "$at"); fi
done

if [ "$cmd" != start ]; then
  [ -n "$port" ] || die "no test server for $folder"
  halt "$port"
  [ "$cmd" != rm ] || rm -rf "${base:?}/$port"
  exit 0
fi

if [ -z "$port" ]; then
  for port in {5180..5199} ''; do
    [ -n "$port" ] || die "all ports are taken: archive-dev list, archive-dev rm"
    [ -e "$base/$port/folder" ] || break
  done
  mkdir -p "$base/$port"
  echo "$folder" >"$base/$port/folder"
fi
at=$base/$port
api=$((port + 3000))
halt "$port"

[ -z "$fresh" ] || rm -f "$at"/*.db "$at"/*.db-*
if [ ! -e "$at/archive.db" ]; then
  [ -e "$source/archive.db" ] || die "no copy of the live database in $source yet"
  need=$(du -cm "$source"/*.db | tail -n 1 | cut -f 1)
  free=$(df -m --output=avail "$at" | tail -n 1)
  [ "$free" -gt $((need + 500)) ] || die "no room for another database (needs $need MB, free $free MB): archive-dev list, archive-dev rm"
  for db in archiver archive; do
    cp "$source/$db.db" "$at/$db.db.part"
    chmod 600 "$at/$db.db.part"
    mv "$at/$db.db.part" "$at/$db.db"
  done
fi
mkdir -p "$at/media" "$at/cosplay" "$at/thumbs" "$at/game-cache" "$at/funscripts"

# run UNIT COMMAND: bash in $main gets the dev shell (BASH_ENV), then goes to the checkout.
run() {
  local unit=$1
  : >"$at/$unit.log"
  systemd-run --user --quiet --collect --unit="archive-dev-$port-$unit" \
    --working-directory="$main" \
    --property=RuntimeMaxSec="${hours}h" \
    --property=StandardOutput="append:$at/$unit.log" \
    --property=StandardError="append:$at/$unit.log" \
    --setenv=BASH_ENV="${BASH_ENV:-}" \
    --setenv=PATH="$PATH" \
    --setenv=ARCHIVE_DB_PATH="$at/archive.db" \
    --setenv=ARCHIVE_ARCHIVER_DB_PATH="$at/archiver.db" \
    --setenv=ARCHIVE_MEDIA_ROOT="$at/media" \
    --setenv=ARCHIVE_COSPLAY_PATH="$at/cosplay" \
    --setenv=ARCHIVE_THUMB_DIR="$at/thumbs" \
    --setenv=ARCHIVE_GAME_CACHE_DIR="$at/game-cache" \
    --setenv=ARCHIVE_FUNSCRIPT_UPLOAD_DIR="$at/funscripts" \
    --setenv=VITE_API_TARGET="http://127.0.0.1:$api" \
    bash -c "cd \"\$1\" && $2" _ "$folder" 9>&-
}
run api "exec uv run uvicorn backend.main:app --reload --reload-dir backend --host 127.0.0.1 --port $api --timeout-graceful-shutdown 5"
run ui "cd frontend && { [ -e node_modules ] || npm ci; } && exec node_modules/.bin/vite --host 0.0.0.0 --port $port --strictPort"

# The first start installs packages and may migrate the database. When the backend fails to start, its
# reloader lives on, waiting for the next change: its log is what tells.
deadline=$((SECONDS + 300)) failed=0
while [ "$SECONDS" -lt "$deadline" ] && [ "$failed" -lt 5 ] && running "$port"; do
  if curl -sf -o /dev/null -m 5 "http://127.0.0.1:$api/api/health"; then
    if curl -sf -o /dev/null -m 5 "http://127.0.0.1:$port/"; then
      address "$port"
      echo "database: $at/archive.db, logs: $at/api.log and ui.log, in the VM: http://127.0.0.1:$port"
      exit 0
    fi
  elif grep -qE '^Traceback|^ERROR' "$at/api.log"; then
    failed=$((failed + 1))
  fi
  sleep 1
done
halt "$port"
tail -n 25 "$at/api.log" "$at/ui.log" >&2
die "it did not start"
