#!/usr/bin/env bash
# Paperless-ngx: containers -> native module (./paperless.nix), the in-window part of
# ./PAPERLESS-CUTOVER.md. Run as root on the NAS from a checkout of this repo:
#
#   bash hosts/nas/paperless-cutover.sh preflight   # read-only, any time before the window
#   bash hosts/nas/paperless-cutover.sh window      # preflight, then the cutover (stops on any failure)
#   bash hosts/nas/paperless-cutover.sh verify      # after the window, read-only
#   bash hosts/nas/paperless-cutover.sh unblock-brotli   # after verify: paperless out of brotli-block.yml
#   bash hosts/nas/paperless-cutover.sh rollback --yes [--discard-native-changes]   # back to the containers
#   bash hosts/nas/paperless-cutover.sh retry-reset --yes   # after a rollback: empty native state for a new window
#
# One phase per invocation, nothing runs that was not named on the command line. `window` has no
# side effect on the containers' data dirs (/volume2/docker/paperless/{data,db}); the stamp that
# lets the native units start is created last, after the restore's counts matched the live ones.
set -Eeuo pipefail

W=/volume2/tmp/paperless-cutover
SHARE=/volume1/Paperless
MEDIA=$SHARE/media
DATA=/var/lib/paperless
ENV=/run/secrets/paperless-env
TRAEFIK=/volume2/docker/traefik/config
WATCHDOG=/volume2/docker/nas-watchdog/watchdog.py
COMPOSE=/volume2/docker/paperless/docker-compose.yml
CONTAINERS=(paperless paperless-db paperless-redis paperless-gotenberg paperless-tika)
UNITS=(paperless-scheduler paperless-task-queue paperless-consumer paperless-web)
# Hard-coded on purpose (the rollback must work with postgres down): paperless.nix' restoredStamp
# is ${services.postgresql.dataDir}/.paperless-db-restored, and its assertion pins schema 18.
STAMP=/var/lib/postgresql/18/.paperless-db-restored
# Rehearsal 2026-11-10: the --no-owner dump of the live DB was 5.75 MB, 157 documents.
MIN_DUMP_BYTES=3000000
# Rehearsal (twice): restore into the module's database printed no ERROR line at all.
EXPECTED_RESTORE_ERRORS=0

# Set by `window` so that a failure tells the truth about how far it got.
FAIL_HOOK=true
STAMPED=0
CONTAINER_STOPPED=0

die() {
  echo "STOP: $*" >&2
  "$FAIL_HOOK"
  echo "Do NOT start the paperless units by hand. See PAPERLESS-CUTOVER.md (Rollback)." >&2
  exit 1
}
trap 'echo "STOP: a step failed (line $LINENO). See PAPERLESS-CUTOVER.md (Rollback)." >&2' ERR
note() { echo "-- $*"; }

# window's FAIL_HOOK: what ran, what was stopped. Never fails itself.
window_failed() {
  trap - ERR
  set +e
  if [ "$STAMPED" = 1 ]; then
    systemctl stop "${UNITS[@]}" 2>/dev/null
    local u running=""
    for u in "${UNITS[@]}"; do systemctl is-active --quiet "$u" && running="$running $u"; done
    if [ -z "$running" ]; then
      echo "The stamp exists, so the native units may have started: they were stopped again." >&2
      echo "native is STOPPED, run: bash $0 rollback --yes" >&2
    else
      echo "The stamp exists and these native units are STILL RUNNING:$running" >&2
      echo "Stop them (systemctl stop${running}), then run: bash $0 rollback --yes" >&2
    fi
  elif [ "$CONTAINER_STOPPED" = 1 ]; then
    echo "The paperless container was stopped by this script (see the '-- N.' lines above); the" >&2
    echo "native units were never started (no stamp). Bring the containers back: bash $0 rollback --yes" >&2
  else
    echo "Nothing was changed: the failure came before the container was stopped." >&2
  fi
}

[ "$(id -u)" = 0 ] || die "run as root"
psql_pg() { runuser -u postgres -- psql -X -At -h /run/postgresql "$@"; }

# Row counts of every table (counts only), the same query on both sides.
COUNTS="SELECT table_name, (xpath('/row/c/text()', query_to_xml(format('select count(*) as c from public.%I', table_name), false, true, '')))[1]::text::bigint FROM information_schema.tables WHERE table_schema = 'public' AND table_type = 'BASE TABLE' ORDER BY 1"
DIGEST="select 'paths_digest', md5(string_agg(coalesce(filename,'')||'|'||coalesce(archive_filename,'')||'|'||checksum, ',' order by id)) from documents_document"
live_sql() { docker exec paperless-db psql -X -U paperless -d paperless -At -F ' = ' -c "$1" </dev/null; }
native_sql() { psql_pg -d paperless -F ' = ' -c "$1"; }

# sha256 of one variable as the container has it and as the env file gives it (bash and
# systemd read the operator step's single-quoted values the same way). Never printed.
same_value() {
  local name=$1 a b
  a=$(docker exec paperless printenv "$name" </dev/null | tr -d '\n' | sha256sum)
  # shellcheck disable=SC1090
  b=$( (set -a; . "$ENV"; printf '%s' "${!name-}") | sha256sum)
  [ "$a" = "$b" ]
}

web_up() { [ "$(curl -s -m 5 -o /dev/null -w '%{http_code}' http://127.0.0.1:28981/accounts/login/)" = 200 ]; }

# Number of migrations not applied yet. A failing paperless-manage is an error (status 1, its
# output on stderr), never "0 pending".
pending_migrations() {
  local out
  out=$(paperless-manage showmigrations --plan 2>&1) || { echo "$out" >&2; return 1; }
  grep -c '^\[ \]' <<<"$out" || true # grep -c prints 0 itself when nothing matches
}

preflight() {
  note "preflight (read-only)"
  [ ! -e "$STAMP" ] || die "$STAMP exists: native paperless was already released"
  [ ! -e "$DATA/src-version" ] || die "$DATA/src-version exists: a native start got as far as the migrations (run retry-reset --yes after the rollback)"
  id paperless | grep -q 'uid=1002(paperless) gid=100(users)' || die "paperless is not uid 1002 / group users"
  systemctl is-active --quiet postgresql.service || die "native postgresql is not running"
  [ "$(psql_pg -d paperless -c "select to_regclass('public.documents_document')")" = "" ] \
    || die "the native paperless database is not empty (a premature start?)"
  [ "$(psql_pg -c "select pg_get_userbyid(datdba) from pg_database where datname='paperless'")" = paperless ] \
    || die "native database paperless missing or not owned by role paperless"
  for u in "${UNITS[@]}"; do
    ! systemctl is-active --quiet "$u" || die "$u is running before the restore"
  done
  for u in docker-tika.service gotenberg.service; do
    systemctl is-active --quiet "$u" || die "$u is not running"
  done
  curl -sf -m 5 http://127.0.0.1:3011/health | grep -q up || die "gotenberg not healthy on :3011"
  curl -sf -m 5 http://127.0.0.1:9998/version >/dev/null || die "tika (container) not answering on :9998"
  [ -z "$(ss -tlnH 'sport = :28981')" ] || die "port 28981 is taken"
  [ "$(docker inspect -f '{{.State.Running}}' paperless 2>/dev/null)" = true ] || die "container paperless not running"
  [ "$(docker inspect -f '{{index .Config.Labels "org.opencontainers.image.version"}}' paperless)" = 3.1.3 ] \
    || die "container is not paperless-ngx 3.1.3: re-rehearse the migrations"
  [ -s "$ENV" ] || die "$ENV missing (sops secret paperless-env, PAPERLESS-CUTOVER.md step 0)"
  [ "$(stat -c '%U %a' "$ENV")" = "paperless 400" ] || die "$ENV is not paperless 0400"
  same_value PAPERLESS_SECRET_KEY || die "PAPERLESS_SECRET_KEY in $ENV differs from the container's"
  same_value PAPERLESS_IGNORE_DATES || die "PAPERLESS_IGNORE_DATES in $ENV differs from the container's"
  # The module's key generator must not have made one up (it does when the env file has no key).
  [ ! -s "$DATA/nixos-paperless-secret-key.env" ] || die "$DATA/nixos-paperless-secret-key.env holds a generated key: remove it, restart paperless-secret-key"
  # nas-watchdog would alert all week about the stopped container.
  local crit
  crit=$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' nas-watchdog 2>/dev/null | sed -n 's/^CRITICAL_CONTAINERS=//p')
  [ -n "$crit" ] || crit=$(grep -A2 '"CRITICAL_CONTAINERS"' "$WATCHDOG" | tr -d ' \n')
  ! grep -q paperless <<<"$crit" || die "nas-watchdog still lists paperless as CRITICAL (runbook: before the window)"
  [ ! -e "$TRAEFIK/paperless.yml" ] || die "$TRAEFIK/paperless.yml exists already (duplicate router)"
  [ -e "$COMPOSE" ] || die "$COMPOSE not found (the window renames it so no second consumer can be started)"
  [ ! -e "$COMPOSE.native-cutover" ] || die "$COMPOSE.native-cutover exists already"
  # Stopping the container kills a consume task half way: wait until none is running.
  [ "$(live_sql "select count(*) from documents_paperlesstask where status = 'STARTED' and date_created > now() - interval '30 minutes'")" = 0 ] \
    || die "a paperless task is running right now: wait for it (Tasks page) and run again"
  note "preflight OK"
}

window() {
  preflight
  umask 077
  install -d -m 700 "$W"
  local t0 t
  t0=$(date +%s)
  FAIL_HOOK=window_failed
  trap 'echo "STOP: a step failed (line $LINENO). See PAPERLESS-CUTOVER.md (Rollback)." >&2; window_failed' ERR

  note "1. stop the app container (no writes to DB or media from here on), keep the others for the dump"
  # restart: unless-stopped would bring them back after a dockerd restart or a reboot.
  CONTAINER_STOPPED=1
  docker update --restart=no "${CONTAINERS[@]}" >/dev/null
  docker stop paperless >/dev/null

  note "2. dumps and live counts"
  live_sql "$COUNTS" > "$W/before.txt"
  live_sql "$DIGEST" >> "$W/before.txt"
  docker exec paperless-db pg_dump -U paperless --no-owner --no-privileges paperless > "$W/paperless.sql" </dev/null
  # The whole cluster, roles included: only for the record, root-only.
  docker exec paperless-db pg_dumpall -U paperless > "$W/paperless-full-pg18.sql" </dev/null
  chmod 600 "$W"/*.sql
  for f in paperless.sql paperless-full-pg18.sql; do
    [ "$(stat -c %s "$W/$f")" -gt "$MIN_DUMP_BYTES" ] || die "$f is smaller than $MIN_DUMP_BYTES bytes"
    tail -c 300 "$W/$f" | grep -q 'dump complete' || die "$f is truncated"
  done
  grep -q '^documents_document = [1-9]' "$W/before.txt" || die "before.txt has no documents"
  docker stop paperless-db paperless-redis paperless-gotenberg paperless-tika >/dev/null
  # A stray `docker compose up -d` in that directory would start a second consumer on the same
  # media next to the native one. Rollback renames it back.
  mv "$COMPOSE" "$COMPOSE.native-cutover"
  note "   $COMPOSE renamed to docker-compose.yml.native-cutover"

  # Nothing from the container's data/ dir: the rehearsal showed its search index is rebuilt anyway
  # (index schema changed in 3.3) and its classifier pickle does not load (other scikit-learn).
  # Both are recreated below, the data dir itself is the rollback and stays untouched.
  note "3. media and export to paperless:users (modes unchanged)"
  t=$(date +%s)
  chown -R -h paperless:users "$MEDIA" "$SHARE/export"
  [ "$(find "$MEDIA" "$SHARE/export" -xdev ! -user paperless | wc -l)" = 0 ] || die "entries left not owned by paperless"
  note "   chown took $(( $(date +%s) - t )) s"

  note "4. restore into the module's database (the stamp does not exist, nothing can start on it)"
  [ ! -e "$STAMP" ] || die "$STAMP exists before the restore"
  runuser -u paperless -- psql -X -h /run/postgresql -d paperless -v ON_ERROR_STOP=0 < "$W/paperless.sql" > /dev/null 2> "$W/restore.err"
  [ "$(grep -c 'ERROR' "$W/restore.err" || true)" = "$EXPECTED_RESTORE_ERRORS" ] \
    || die "restore.err does not have exactly $EXPECTED_RESTORE_ERRORS errors (see $W/restore.err)"
  native_sql "$COUNTS" > "$W/after.txt"
  native_sql "$DIGEST" >> "$W/after.txt"
  diff "$W/before.txt" "$W/after.txt" || die "row counts or stored paths differ after the restore"

  note "5. stamp (last), start, wait"
  # From here on a failure stops the native units again (window_failed).
  STAMPED=1
  install -o postgres -g postgres -m 640 /dev/null "$STAMP"
  systemctl start --no-block paperless-scheduler.service
  local up=0
  for _ in $(seq 300); do # 10 minutes; rehearsed: see PAPERLESS-CUTOVER.md (Downtime)
    if web_up; then up=1; break; fi
    if systemctl is-failed --quiet paperless-scheduler.service \
      || systemctl is-failed --quiet paperless-prepare.service; then break; fi
    sleep 2
  done
  [ "$up" = 1 ] || die "paperless-web did not answer within 10 minutes (journalctl -u paperless-prepare -u paperless-scheduler -u paperless-web)"
  for u in "${UNITS[@]}"; do systemctl is-active --quiet "$u" || die "$u is not active"; done
  local pending
  pending=$(pending_migrations) || die "paperless-manage showmigrations failed (output above)"
  [ "$pending" = 0 ] || die "$pending migrations still pending"
  # >=: a scan that waited in consume during the window is consumed right after the start.
  [ "$(native_sql "select count(*) from documents_document")" -ge "$(sed -n 's/^documents_document = //p' "$W/before.txt")" ] \
    || die "documents were lost by the migrations"

  note "   classifier: retrain now instead of at the next hourly run (rehearsed: 8 s)"
  paperless-manage document_create_classifier > "$W/classifier.log" 2>&1 \
    || note "   WARN: classifier training failed ($W/classifier.log); the hourly task retries, nothing else depends on it"

  note "6. Traefik route (only now: the container's docker-label router is gone with it)"
  # Written aside and renamed: Traefik's file provider must never read half a file (and only reads
  # *.yml / *.yaml / *.toml). World-readable like the other files there.
  cat > "$TRAEFIK/paperless.yml.new" <<'YAML'
http:
  routers:
    paperless:
      rule: "Host(`paperless.abdinghoff.org`)"
      entryPoints:
        - websecure
      service: paperless
      middlewares:
        - crowdsec
      tls:
        certResolver: letsencrypt-abdinghoff
  services:
    paperless:
      loadBalancer:
        servers:
          - url: "http://host.docker.internal:28981"
YAML
  chmod 644 "$TRAEFIK/paperless.yml.new"
  mv "$TRAEFIK/paperless.yml.new" "$TRAEFIK/paperless.yml"
  trap - ERR
  FAIL_HOOK=true
  note "OK: native paperless is up, $(( $(date +%s) - t0 )) s since the container stopped. Now: verify."
}

verify() {
  note "verify (read-only)"
  web_up && echo "local login page: 200"
  docker exec traefik wget -q -S -O /dev/null http://host.docker.internal:28981/accounts/login/ 2>&1 | grep -m1 'HTTP/' || true
  curl -s -m 10 -o /dev/null -w 'public: %{http_code}\n' https://paperless.abdinghoff.org/accounts/login/
  curl -s -m 10 -o /dev/null -w 'brotli POST: %{http_code} (403 while brotli-block lists paperless)\n' -X POST \
    -H 'Content-Encoding: br' https://paperless.abdinghoff.org/api/x
  echo "version: $(paperless-manage shell -c 'from paperless.version import __full_version_str__ as v; print(v)' 2>/dev/null | tail -1)"
  echo "python brotli: $(paperless-manage shell -c 'import brotli; print(brotli.__version__)' 2>/dev/null | tail -1)"
  echo "documents: $(native_sql 'select count(*) from documents_document')"
  echo "pending migrations: $(pending_migrations || echo 'UNKNOWN (paperless-manage showmigrations failed)')"
  journalctl -u paperless-consumer -b --no-pager | grep -E 'Watching|PatternError' | tail -3 || true
  systemctl is-active "${UNITS[@]}" docker-tika gotenberg redis-paperless || true
  echo "media not owned by paperless: $(find "$MEDIA" -xdev ! -user paperless | wc -l)"
  getfacl -cp "$SHARE" "$SHARE/consume" 2>/dev/null | grep paperless || true
}

unblock_brotli() {
  local f=$TRAEFIK/brotli-block.yml v host
  host='Host(`paperless.abdinghoff.org`)'
  v=$(paperless-manage shell -c 'import brotli; print(brotli.__version__)' 2>/dev/null | tail -1)
  [ "$(printf '%s\n' 1.2.1 "$v" | sort -V | head -1)" = 1.2.1 ] || die "paperless runs python brotli $v (< 1.2.1)"
  grep -qF "$host" "$f" || { note "paperless is not in $f"; return; }
  cp -p "$f" "$W/brotli-block.yml.before"
  sed -i "s/ || ${host}//" "$f" # ( ) | and backtick are literal in a BRE
  ! grep -qF "$host" "$f" || die "could not remove paperless from $f (backup: $W/brotli-block.yml.before)"
  # The file's comments describe why hosts are in it: leave a dated line, and show what else
  # still mentions paperless so the prose can be corrected by hand.
  printf '# %s: paperless.abdinghoff.org removed from the rule (native Paperless, python brotli %s >= 1.2.1; paperless-cutover.sh unblock-brotli).\n' \
    "$(date +%F)" "$v" >> "$f"
  note "removed; Traefik reloads the file provider by itself. Backup: $W/brotli-block.yml.before"
  grep -n '^[[:space:]]*#.*[Pp]aperless' "$f" | grep -v 'unblock-brotli' \
    | sed 's/^/   comment still mentions paperless, check it: /' || true
}

# Same numbers as before.txt, from the native database. Prints "documents" and the path digest.
native_state() {
  local docs digest
  docs=$(native_sql "select count(*) from documents_document") || return 1
  digest=$(native_sql "$DIGEST") || return 1
  printf 'documents_document = %s\n%s\n' "$docs" "$digest"
}

rollback() {
  local yes=0 discard=0 a
  for a in "$@"; do
    case "$a" in
      --yes) yes=1 ;;
      --discard-native-changes) discard=1 ;;
      *) die "unknown argument $a" ;;
    esac
  done
  [ "$yes" = 1 ] || die "rollback needs --yes"
  note "rollback to the containers"

  # What the native instance has done since the cutover is lost by a rollback: the containers'
  # database and files are exactly as the window left them. Compare the native state with the one
  # the window recorded; any difference (new, deleted, renamed documents) needs --discard-native-changes.
  if [ -e "$STAMP" ]; then
    local now before_state
    if [ ! -s "$W/before.txt" ]; then
      now=""; before_state=""
    else
      before_state=$(grep -E '^(documents_document|paths_digest) = ' "$W/before.txt")
      now=$(native_state 2>/dev/null) || now=""
    fi
    if [ -z "$now" ] || [ "$now" != "$before_state" ]; then
      if [ "$discard" != 1 ]; then
        echo "REFUSED: the native instance is not in the state the window left it in," >&2
        if [ -z "$now" ]; then
          echo "(or its state, or $W/before.txt, cannot be read: postgres down?)." >&2
        else
          echo "documents / stored file names changed since the cutover:" >&2
          diff <(printf '%s\n' "$before_state") <(printf '%s\n' "$now") >&2 || true
        fi
        echo "A rollback loses documents added since, and file moves (FILENAME_FORMAT renames after a" >&2
        echo "metadata edit, emptied trash, consumed scans) are not in the containers' database." >&2
        echo "First export what is there (readable by paperless; needs the native units):" >&2
        echo "  paperless-manage document_exporter $SHARE/export/before-rollback-\$(date +%F)" >&2
        echo "then run again with --discard-native-changes." >&2
        exit 1
      fi
      note "native changes are DISCARDED (--discard-native-changes)"
    else
      note "native state equals the window's: nothing is lost"
    fi
  fi

  # Units that are not loaded make `systemctl stop` fail: look at the result instead.
  systemctl stop "${UNITS[@]}" 2>/dev/null || true
  for a in "${UNITS[@]}"; do
    ! systemctl is-active --quiet "$a" || die "$a is still active after stop"
  done
  if [ -e "$STAMP" ] && [ -s "$W/before.txt" ]; then
    # documents that landed between the check and the stop
    if [ "$(native_state 2>/dev/null || true)" != "$(grep -E '^(documents_document|paths_digest) = ' "$W/before.txt")" ] && [ "$discard" != 1 ]; then
      note "WARN: the native state changed while stopping (a consume finished): those documents are lost"
    fi
  fi
  rm -f "$STAMP" "$TRAEFIK/paperless.yml" "$TRAEFIK/paperless.yml.new"
  if [ -e "$W/brotli-block.yml.before" ] && ! grep -qF 'Host(`paperless.abdinghoff.org`)' "$TRAEFIK/brotli-block.yml"; then
    cp -p "$W/brotli-block.yml.before" "$TRAEFIK/brotli-block.yml"
  fi
  # Before the containers: nothing can compose-up between the two.
  if [ -e "$COMPOSE.native-cutover" ] && [ ! -e "$COMPOSE" ]; then
    mv "$COMPOSE.native-cutover" "$COMPOSE"
  fi
  docker update --restart=unless-stopped "${CONTAINERS[@]}" >/dev/null
  docker start paperless-db paperless-redis paperless-gotenberg paperless-tika >/dev/null
  docker start paperless >/dev/null
  note "containers started. Put paperless back into nas-watchdog's CRITICAL list (runbook)."
  note "the native database still holds the restore and $DATA may hold a version stamp: before a retry, run 'retry-reset --yes'."
}

# After a rollback, before a second window: the native side back to what preflight wants. Keeps
# the (empty) nixos-paperless-secret-key.env and the sops env file.
retry_reset() {
  [ "${1:-}" = --yes ] || die "retry-reset needs --yes"
  note "retry-reset: empty the native Paperless state"
  [ ! -e "$STAMP" ] || die "$STAMP exists: run rollback --yes first"
  for u in "${UNITS[@]}"; do
    ! systemctl is-active --quiet "$u" || die "$u is running: run rollback --yes first"
  done
  [ "$(docker inspect -f '{{.State.Running}}' paperless 2>/dev/null)" = true ] \
    || die "container paperless is not running: run rollback --yes first (the containers are the live system)"
  systemctl is-active --quiet postgresql.service || die "native postgresql is not running"
  [ "$(psql_pg -c "select pg_get_userbyid(datdba) from pg_database where datname='paperless'")" = paperless ] \
    || die "native database paperless missing or not owned by role paperless: refusing to drop it"
  [ ! -s "$DATA/nixos-paperless-secret-key.env" ] || die "$DATA/nixos-paperless-secret-key.env holds a generated key: fix paperless-env first"
  # Not `systemctl restart postgresql-setup`: that restarts Immich too.
  psql_pg -c 'DROP DATABASE paperless WITH (FORCE)'
  psql_pg -c 'CREATE DATABASE paperless OWNER paperless'
  # src-version makes the scheduler's preStart skip `migrate` on the next start.
  rm -f "$DATA/src-version" "$DATA/celerybeat-schedule.db" "$DATA/classification_model.pickle"
  if [ -d "$DATA/index" ]; then find "$DATA/index" -mindepth 1 -delete; fi
  note "done. Read $W/restore.err if you have not, then: preflight, and window again."
  note "(the private dumps in $W are overwritten by the next window; delete them when done: rm -rf $W)"
}

case "${1:-}" in
  preflight) preflight ;;
  window) window ;;
  verify) verify ;;
  unblock-brotli) unblock_brotli ;;
  rollback) shift; rollback "$@" ;;
  retry-reset) shift; retry_reset "$@" ;;
  *) echo "usage: $0 preflight|window|verify|unblock-brotli|rollback --yes [--discard-native-changes]|retry-reset --yes" >&2; exit 2 ;;
esac
