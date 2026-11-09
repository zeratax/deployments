# Immich: containers → native NixOS module (STAGE-B row 10)

Rehearsed 2026-11-09 in a VM on the NAS against a real `pg_dump` of the live database, nixpkgs-nas
`f4a03c0`: Immich 3.3.5 → 3.3.6, PostgreSQL 14.19 → 18.6, vchord 0.4.3 → 1.1.1, vector 0.8.1 → 0.8.7.
`./immich.nix` is the module (not imported yet). `tests/immich.nix` is the check without private data.
Importing it also drops `Photos` from `storage.nix`' `mediaLibraries` (conditional on `services.immich.enable`),
so the two cannot land apart. The backup change (`backup/backup.sh`) ships in the same deploy as step 1.

Guard: `immich.nix` asserts Immich 3.3.6, postgres schema 18 and vchord 1.1.1. A nixpkgs bump that moves
any of them fails the build on purpose: dump first, then bump the assertion deliberately.
Ids: `immich` is uid/gid 1100 (pinned in `immich.nix`).

## Result

Row counts, restored DB vs. live DB, measured at dump time:

| | live (14.19) | restored (18.6, after 3.3.6 started) |
|---|---|---|
| assets | 44,337 | 44,337 |
| users | 4 | 4 |
| albums | 1 | 1 |
| persons | 1,143 | 1,143 |
| asset_face / face_search | 17,867 / 17,867 | 17,867 / 17,867 |
| smart_search | 42,155 | 42,155 |
| asset_file | 86,577 | 86,577 |
| asset_exif | 44,332 | 44,332 |
| migrations (kysely) | 101, same last | 101, same last |
| base-table column digest, indexes, triggers, functions | `210a0913…`, 254, 51, 28 | identical |
| top-10 nearest neighbours, one CLIP and one face vector | | identical to live, same order |

- `/api/server/ping` = pong, version 3.3.6. DB migrations: none pending, 3.3.5 → 3.3.6 changes no schema.
- `clip_index` / `face_index` (vchordrq) were rebuilt by the restore and are used: `Index Scan using clip_index` / `face_index`.
- `POST /api/search/smart` works end to end with the CLIP model on CPU (the VM has no GPU).
- Thumbnails and originals of real rows resolve through `/data` (HTTP 200; placeholder files at the
  paths the DB holds). Uploads land in the bind, `immich:immich 644`.
- Restore writes exactly 7 errors, all `must be owner of extension …` from `COMMENT ON EXTENSION`.
  The extensions already exist (the module creates them). Harmless, expected.
- First start re-imports geodata (bundled data differs from the DB's), a few seconds. The API process
  logs "Detected schema drift" for the `geodata_places` indexes while that import has them dropped.
  Transient: indexes are back, a restart logs no drift.

Not tested, see "Not rehearsed" at the end.

## Decisions

**Paths.** Every stored path is `/data/...` (originals, previews, thumbnails, encoded video, person
thumbnails); `system_metadata.MediaLocation` is `/data`. `mediaLocation = "/data"` plus
`BindPaths=/volume1/Media/Photos:/data`. Not `mediaLocation = /volume1/...`: it would trigger
Immich's path rewrite and the module's tmpfiles `e` rule would set the share to `0700 immich` at every
activation.

**User: dedicated `immich` user and group.** Measured: the tree is uniform, 217,624 entries
`root:root`, dirs `0755`, files `0644`, root `jonaa:admin 0770` (`storage.nix`). Immich writes
`.immich` and new files into every folder, so root-owned does not work, for any non-root user.
`jonaa` is out: SMB forces jonaa:admin, so every SMB user of the Media share could then rewrite and
delete the library. `chown -R immich:immich` keeps today's access (SMB reads through other-bits,
cannot write). Root dir becomes `immich:admin 0750`: `immich` enters as owner, SMB as group, others
not. **`storage.nix` must stop managing Photos**, otherwise `z` resets it to `jonaa:admin 0770` on every
mount and Immich can't enter. It does so by itself whenever `services.immich.enable` is set, so importing
`immich.nix` is the single edit. `UMask=0022` overrides the
module's `0077`, which would make new uploads unreadable over SMB. Nothing outside the tree changes.

**Hardware.** The module's only knob is `accelerationDevices`, and it applies to both units; set to
`/dev/dri/renderD128`. Group `render` added to both units (the node is `0666` today, this keeps it
working if that tightens). `hardware.graphics` in `hardware.nix` already provides the drivers.
- OpenVINO: nixpkgs' `immich-machine-learning` supports it (onnxruntime built with OpenVINO, autodetected;
  no `DEVICE=` needed). On the NAS with the pinned packages: providers `OpenVINO, CPU`, device `GPU`,
  inference on GPU.0 ran. Nothing lost.
- QSV: pinned `jellyfin-ffmpeg` encodes `h264_qsv`, `hevc_qsv`, `h264_vaapi` on the host in a clean
  environment. But **`ffmpeg.accel` is `disabled` in the DB**: Immich does not transcode with QSV
  today despite `/dev/dri` in the compose file. Nothing to carry over; the setting is one click later.
- Model cache: `/var/cache/immich` (module's `CacheDirectory`). Copy `clip`, `facial-recognition` and
  `ocr` without the `openvino/` compile dirs (~790 MB, avoids a Hugging Face dependency on first use).
  The compile blobs (~18 GB, mostly OCR) are per OpenVINO version and rebuilt on demand.

**Traefik.** File-provider router, below. `host.docker.internal` already exists in the Traefik
container and `br-+` is trusted in `network.nix` (same path as zellij). Port 2283 stays LAN-reachable
as today. `IMMICH_TRUSTED_PROXIES`' default covers the docker addresses. `brotli-block.yml` stays as it
is: it matches the host name and does not care what's behind it.

**Redis.** Module-managed, unix socket. BullMQ queue contents aren't migrated; jobs queued at the
moment of cutover are lost and can be re-run from the admin job page.

**Settings.** `.env` holds `UPLOAD_LOCATION`, `TZ`, `IMMICH_VERSION`, `DB_PASSWORD`, `DB_USERNAME`,
`DB_DATABASE_NAME`. All gone or replaced: paths by BindPaths, `TZ` from `time.timeZone`, version by
nixpkgs-nas, DB by peer auth over the unix socket. **No sops secret is needed**, so
`secrets/nas.yaml` and `.sops.yaml` don't change. DB-stored settings: only `server.externalDomain` and
`storageTemplate.enabled`. No container hostnames; ML URL is the env default (`http://localhost:3003`,
confirmed in `/api/system-config` on the restored DB).

**Stamp.** `${postgresql.dataDir}/.immich-db-restored` (`/var/lib/postgresql/18/`), created with
`install -o postgres -g postgres -m 640 /dev/null`. Not under `/var/lib/immich`: that directory does not
exist while the condition holds the unit back (`StateDirectory=` only runs on a start). Next to the
database it also dies with it, so a new, empty postgres major can never inherit a stamp.

**Backups** (`backup/backup.sh`, **same deploy as step 1**, not after): the Immich dump is conditional.
While the `immich_postgres` container runs it is `docker exec ... pg_dumpall`; once the containers are
stopped it is `runuser -u postgres -- pg_dumpall` against the native postgres, but only if that holds the
restored database (a table `asset`), so the module's empty database never overwrites the real dump. The
dump goes to a tmp file and replaces `immich.sql` only if it succeeded and is non-empty; a failure keeps
the previous dump and marks the whole run `failed` in `restic-status.json` (and the unit fails, so it is
pushed). The old `docker exec > immich.sql` truncated the file on a failure and restic backed up 0 bytes.
After the cutover the database lives on the root disk (`/var/lib/postgresql/18`), in neither btrbk nor
`MAIN_SET`: **`immich.sql` is the only backup of it.** Paperless and jellystat stay on `docker exec`
(still a warning only). `/volume1/Media/Photos` stays in `MAIN_SET`. Covered in `backup/test.nix`: docker
path, native path, no restored DB, broken dump, recovery.

## Runbook

Run as root on the NAS. Commands are for one shell; `$C` is `/volume2/docker/immich`.

```bash
C=/volume2/docker/immich; W=/volume2/tmp/immich-cutover; install -d -m 700 "$W"
cat > "$W/count.sql" <<'SQL'
\pset format unaligned
\pset fieldsep ' = '
\pset tuples_only on
SELECT 'assets', count(*) FROM asset;
SELECT 'users', count(*) FROM "user";
SELECT 'albums', count(*) FROM album;
SELECT 'person', count(*) FROM person;
SELECT 'asset_face', count(*) FROM asset_face;
SELECT 'face_search', count(*) FROM face_search;
SELECT 'smart_search', count(*) FROM smart_search;
SELECT 'asset_file', count(*) FROM asset_file;
SQL
```

### Before the window (no downtime)

Gate: STAGE-B's "step A survived three unattended reboots".

1. In the repo: `./immich.nix` added to `imports` in `default.nix` (that alone removes `Photos` from
   `storage.nix`' roots; nothing else to edit there). The backup change rides in the same deploy.
   Build and deploy (`nh os switch`). This starts native postgres 18 and ML; `immich-server` is held back
   by the stamp, the containers keep running. The first backup run after this deploy still dumps through
   the container (it runs), so the dump path is the same as before until the window.

   ```bash
   sudo -u postgres psql -Atc 'select version()'                 # 18.x
   sudo -u postgres psql -d immich -Atc "select extname, extversion from pg_extension order by 1"
   systemctl show -p ConditionResult --value immich-server       # no
   ss -tlnp | grep ':2283'                                       # docker-proxy, nothing else
   ls -la /var/lib/postgresql/18/.immich-db-restored             # must NOT exist yet
   id immich                                                     # uid=1100 gid=1100
   ```

2. Ownership, while Immich runs (containers are root, unaffected). Bumps ctime: the next restic run
   re-reads the 166 GB, so don't do it right before the 03:30 backup if it matters.

   ```bash
   find /volume1/Media/Photos -mindepth 1 -xdev ! -user immich -exec chown -h immich:immich {} +
   chown immich:admin /volume1/Media/Photos && chmod 0750 /volume1/Media/Photos
   ```

3. Model cache.

   ```bash
   M=$(docker volume inspect immich_model-cache --format '{{.Mountpoint}}')
   rsync -a --exclude='openvino/' "$M"/ /var/cache/immich/
   chown -R immich:immich /var/cache/immich
   systemctl restart immich-machine-learning
   ```

### Window (expected ~5 minutes, see "Downtime")

First, by hand, before the script: nas-watchdog has `immich_server` in its default `CRITICAL` list
(`/volume2/docker/nas-watchdog/watchdog.py`, around line 72), so a stopped container would fire an alert
all week. Remove `immich_server` from that list and `docker restart nas-watchdog`. Restore it on
rollback. (The native unit reports through `onFailure=` / `nas-notify` instead.)

Then one script, so a failed step stops the window instead of running on into the next one. It has no
side effect past the restore until the stamp exists. On any failure it prints what to do and exits;
the answer is always the **Rollback** section (the containers' data dir was never written).

```bash
cat > "$W/window.sh" <<'SCRIPT'
set -euo pipefail
C=/volume2/docker/immich; W=/volume2/tmp/immich-cutover
STAMP="$(sudo -u postgres psql -Atc 'show data_directory')/.immich-db-restored"
trap 'echo "STOP: a step failed (line $LINENO). Do NOT start immich-server by hand. Run the Rollback section now." >&2' ERR
die(){ echo "STOP: $*. Run the Rollback section now." >&2; exit 1; }

cd "$C"
docker compose stop immich-server immich-machine-learning
# restart: always brings a "stopped" container back after any dockerd restart or reboot
docker update --restart=no immich_server immich_machine_learning immich_postgres immich_redis

find /volume1/Media/Photos -mindepth 1 -xdev ! -user immich -exec chown -h immich:immich {} +

docker exec immich_postgres pg_dump -U postgres --no-owner --no-privileges immich > "$W/immich.sql"
docker exec immich_postgres pg_dumpall -U postgres > "$W/immich-full-pg14.sql"
chmod 600 "$W"/*.sql
# live: 593 MB SQL. Both dumps must be plausible and complete (both pg_dump and pg_dumpall end with a "dump complete" line).
for f in immich.sql immich-full-pg14.sql; do
  [ "$(stat -c %s "$W/$f")" -gt 300000000 ] || die "$f is smaller than 300 MB"
  tail -c 300 "$W/$f" | grep -q 'dump complete' || die "$f is truncated"
done
docker exec -i immich_postgres psql -U postgres -d immich < "$W/count.sql" | tee "$W/before.txt"
[ "$(grep -c '^assets = ' "$W/before.txt")" = 1 ] || die "before.txt has no counts"
docker compose stop database redis

# the stamp is not there yet, so immich-server cannot run against the DB while it is restored
[ ! -e "$STAMP" ] || die "$STAMP exists before the restore"
sudo -u immich psql -X -d immich -v ON_ERROR_STOP=0 < "$W/immich.sql" > /dev/null 2> "$W/restore.err"
[ "$(grep -c 'ERROR' "$W/restore.err")" = 7 ] || die "restore.err does not have exactly the 7 expected errors"
if grep 'ERROR' "$W/restore.err" | grep -qv 'must be owner of extension'; then die "unexpected restore errors"; fi
sudo -u postgres psql -d immich < "$W/count.sql" | tee "$W/after.txt"
diff "$W/before.txt" "$W/after.txt" || die "row counts differ after the restore"

install -o postgres -g postgres -m 640 /dev/null "$STAMP"
systemctl start immich-server
up=0
for i in $(seq 60); do   # 2 minutes (rehearsed: 8 s)
  if curl -sf http://localhost:2283/api/server/ping | grep -q pong; then up=1; break; fi
  sleep 2
done
[ "$up" = 1 ] || die "immich-server did not answer within 2 minutes (journalctl -u immich-server)"
curl -s http://localhost:2283/api/server/version; echo      # 3.3.6
systemctl is-active immich-server immich-machine-learning

# only now: immich_server is stopped, so its docker-label router is gone first
cat > /volume2/docker/traefik/config/immich.yml <<'YAML'
http:
  routers:
    immich:
      rule: "Host(`photos.abdinghoff.org`)"
      entryPoints:
        - websecure
      service: immich
      middlewares:
        - crowdsec
      tls:
        certResolver: letsencrypt-abdinghoff
  services:
    immich:
      loadBalancer:
        servers:
          - url: "http://host.docker.internal:2283"
YAML
trap - ERR
echo "OK: restored and running. Check 'journalctl -u immich-server -n 100' (migrations finished, mount checks OK), then Verify."
SCRIPT
bash "$W/window.sh"
```

If it stops: do not retry blindly. A failure before the `install ... "$STAMP"` line leaves the containers'
data untouched and the native DB possibly half restored: Rollback, then "Retry after a failed restore".
The stamp is created last, after the counts matched, and never by hand before that.

### Verify

```bash
docker exec traefik wget -qO- http://host.docker.internal:2283/api/server/ping   # pong
curl -sI https://photos.abdinghoff.org/ | head -1                                 # 200
curl -s -o /dev/null -w '%{http_code}\n' -X POST -H 'Content-Encoding: br' https://photos.abdinghoff.org/api/x  # 403 (brotli-block)
curl -s http://[::1]:2283/api/server/ping                                         # pong (IMMICH_HOST="" binds IPv6 too)
journalctl -u immich-machine-learning --no-pager -n 50
```

In the browser and the phone app: timeline with real thumbnails, one original, a smart search, a face
page, upload one photo, and confirm the file appears as `immich:immich 644` under
`/volume1/Media/Photos/upload`. The upload, then the admin job page shows no failed jobs.

**GPU, explicitly** (the VM had none, and OpenVINO falls back to CPU without any error). Run a few smart
searches, then:

```bash
journalctl -u immich-machine-learning --no-pager | grep -iE 'providers|openvino|GPU'   # OpenVINO listed, device GPU
fuser -v /dev/dri/renderD128                                                           # the ML python process holds it
intel_gpu_top -l                                                                       # Render/Compute busy during a search
```

No render node held, or an idle GPU while searches run, means CPU. Then check the unit sandbox first
(`DeviceAllow` / `PrivateDevices`, `systemctl cat immich-machine-learning`). Search still works on CPU, only slower.

**Backup, the native dump path, once.** The nightly run at 03:30 is the first real one; do not wait for it:

```bash
systemctl start restic-backup.service     # re-reads Photos after the chown (ctime), takes a while
ls -l /volume2/docker/restic/dumps/immich.sql          # hundreds of MB, NOT 0
grep -A1 -- '-- dump immich' /volume2/docker/restic/backup.log | tail -2   # "ok"
jq -r '.result, .note' /volume2/docker/restic-status.json                  # success
```

Until this has passed, the database has no backup newer than `$W/immich.sql`.

### After a week

Separate revisions: remove the containers and `$C/postgres`; (`backup.sh` is already done, it shipped with step 1); delete
`$W` (it holds private dumps). Until then `$W` and the old data dir are the rollback.

## Rollback

```bash
systemctl stop immich-server
rm -f /var/lib/postgresql/18/.immich-db-restored
rm -f /volume2/docker/traefik/config/immich.yml
docker update --restart=always immich_server immich_machine_learning immich_postgres immich_redis
cd /volume2/docker/immich && docker compose start
```

Then put `immich_server` back into nas-watchdog's `CRITICAL` list (`/volume2/docker/nas-watchdog/watchdog.py`)
and `docker restart nas-watchdog`. The backup follows by itself: with `immich_postgres` running again, the
dump goes through `docker exec`.

The container data dir was never written. The chown stays: root containers don't care. Anything
uploaded since the cutover exists only in the native DB and as files on disk that the old DB doesn't
know about, so roll back early or re-import those.

Rollback is only fully clean before the first night. The native nightly jobs act on disk (trash
cleanup deletes assets the native DB has marked deleted, orphan and missing-file checks, storage
migration), so after the first 02:00 run files can be gone that the old container DB still lists. Past
that point rolling back means restoring those files from restic (`/volume1/Media/Photos` is in `MAIN_SET`)
or accepting the broken rows.

Leaving postgres 18 and ML running does no harm. To undo the config too, deploy the previous
revision (`"Photos"` back in `mediaLibraries`; the root goes back to `jonaa:admin 0770` on the next
mount, which the containers don't care about).

Retry after a failed restore (not rehearsed):

```bash
systemctl stop immich-server; rm -f /var/lib/postgresql/18/.immich-db-restored
sudo -u postgres psql -c 'DROP DATABASE immich'
systemctl restart postgresql-setup   # recreates the DB and extensions from the module
# then run the window script again (it refuses to start if the stamp exists)
```

## Downtime

Measured: dump 3 s on the live DB (`pg_dumpall`, 593 MB SQL, 702 MB database), restore 19 s (VM with
6 cores, 8 GB, NVMe, `nice -n 19 ionice -c3`), start to `pong` 8 s. About 30 s of machine time. Budget
**~5 minutes** with the stops, checks and Traefik reload. Steps 1 to 3 happen outside the window.
The real chown's duration on the HDD array was not measured; it runs outside the window, and the
in-window one only touches what changed since.

## What could go wrong

- **Containers come back after a reboot.** `restart: always` restarts stopped containers when dockerd
  restarts. Hence the `docker update --restart=no`.
- **Native server started on an empty DB** would claim the schema. The stamp holds it back; never
  create the stamp before the restore (the window script creates it last, after the counts matched).
- **Permission denied at mount checks**: a chown step missed, or `storage.nix` still lists `Photos`
  and a mount reset the root to `jonaa:admin 0770` (it does not while `immich.nix` is imported).
- **Backup of an empty database.** The module's fresh native DB has no `asset` table, so the dump
  refuses it (run marked failed) instead of replacing `immich.sql` with an empty cluster.
- **nas-watchdog** alerts all week about a stopped `immich_server` if it was not taken out of `CRITICAL`.
- **Duplicate router** if `immich.yml` lands while `immich_server` runs (same rule, two providers).
- **OpenVINO silently falls back to CPU** if the sandbox hides something the GPU needs: search works,
  only slower. Check explicitly after the start, see Verify (GPU).
- **`gunicorn: Control server error ... /var/empty/.gunicorn`** in the ML log is cosmetic.

## Not rehearsed

- GPU under the real unit sandbox (`PrivateUsers`, `DeviceAllow`): the VM has no GPU; the OpenVINO and
  QSV runs were plain processes on the host.
- ML in the VM: CLIP text search only, no face detection or OCR.
- Real HDD chown (time, ctime fallout) and the real `storage.nix` rule change; the VM reproduces the
  owners and modes on a fake tree.
- Real thumbnails and originals: the rows are real, the files are placeholders.
- Traefik → host route and clients: nothing in the rehearsal touched Traefik or the network.
- `/api/server/statistics` on the restored DB (41,937 photos, 171 videos) was not compared with the
  live API.
- Retry procedure above.
