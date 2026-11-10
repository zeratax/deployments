# Paperless-ngx: containers → native NixOS module (STAGE-B row 11)

Rehearsed 2026-11-10 in a VM on the NAS against a real `pg_dump` of the live database, nixpkgs-nas
`f4a03c0`: paperless-ngx 3.1.3 → 3.3.4, PostgreSQL 18.4 (container) → 18.6 (the shared native one),
Tika 3.2.3 (container) → 2.9.3 (nixpkgs; **the rehearsal only**, see Tika / Gotenberg: the module now keeps Tika
3.2.3 as a container), Gotenberg 8.25.1 → 8.36.0, python brotli 1.2.0 → 1.2.1.

- `./paperless.nix`: the module (not imported yet).
- `./paperless-cutover.sh`: the window, as a script with one phase per call (`preflight`, `window`,
  `verify`, `unblock-brotli`, `rollback --yes [--discard-native-changes]`, `retry-reset --yes`). **Run the script. Do not copy commands out of this
  file into a shell**: the window is in the script so a failed step stops it.
- `./paperless-secret.sh`: step 0, the secrets into sops (Jona, on surface).
- `tests/paperless.nix`: the check without private data. The backup change is in `backup/backup.sh`.

Guard: `paperless.nix` asserts paperless-ngx 3.3.4 and postgres schema 18 (Django migrations are
one-way: dump first, then bump deliberately), and python brotli ≥ 1.2.1 (else paperless goes back into
`brotli-block.yml`). Ids: `paperless` is uid 1002, group `users` (gid 100), both from `users.nix`.

## Result

Live database at dump time (`pg_dump --no-owner --no-privileges`, 5.75 MB) vs. the restore into the
module's database, before and after native 3.3.4 ran its migrations. Counts of every table were taken;
these are the ones that matter:

| | live (3.1.3, pg 18.4) | restored (pg 18.6) | after 3.3.4 started |
|---|---|---|---|
| documents | 157 | 157 | 157 (API: 157, statistics: 157) |
| tags / correspondents / document types | 50 / 28 / 23 | same | same (API too) |
| storage paths / custom fields / custom field instances | 1 / 7 / 0 | same | same (API too) |
| notes / saved views | 0 / 0 | 0 / 0 | 0 / 0 |
| users (count) / groups | 6 / 1 | 6 / 1 | 6 / 1 |
| workflows / triggers / actions | 6 / 7 / 7 | same | same (API: 6) |
| mail accounts / mail rules (count) | 0 / 0 | 0 / 0 | 0 / 0 |
| share links / API tokens / sessions (counts) | 1 / 4 / 15 | same | same |
| object permissions (group) | 8 | 8 | 8 |
| all 75 tables | | **identical to live** (diff of every count) | only additions: `auth_permission` 182→186, `django_content_type` 45→46, new table `documents_documentbarcode` (0) |
| `filename`/`archive_filename`/`checksum` digest | `20ef8396…` | identical | identical (migrations moved no file) |
| django migrations | 242 (documents 131, paperless 15) | identical per app | 247 (documents 133, paperless 18), 0 pending |

- Restore: **0 errors** (twice), 1.3 s. Schema digest after restore equals live (`ba59694d…`).
- First start: migrations + search reindex (`Search index schema version mismatch - rebuilding`) and
  web answering after **13.9 s**. All four units active, no traceback.
- Paths: with placeholders at every path the DB holds (471 files) plus a real sample of 5 documents
  (15 files), all 157 originals, 157 archive versions and 157 thumbnails resolve
  (`source_path`/`archive_path`/`thumbnail_path`, 0 missing), and the 5 real ones match their stored
  checksums (sha256 since 3.x).
- The container's classifier pickle does not load under nixpkgs' scikit-learn; `document_create_classifier`
  rebuilt it in 7.8 s (the window does that).
- On the restored DB: upload of an image-only PDF (OCR text found, archive PDF), a docx (Tika text +
  Gotenberg PDF) and an eml all succeeded in 3–8 s each; full-text search finds the OCR'd word; new
  files `paperless:users 644`.
- The rehearsal VM had no network at all (`-nic none`); the dump, the data copy and the sample were
  shared in read-only at runtime (virtiofs), never a store path. Everything was deleted afterwards.

## Decisions

**Paths.** The DB stores `filename` relative to `media/documents/originals`, `archive_filename`
relative to `media/documents/archive`, thumbnails by id (`thumbnails/<id:07>.webp`). No absolute path
anywhere: 0 of 157 rows start with `/`, the one storage path is a template, no workflow trigger has a
`filter_path`. So no BindPaths: `mediaDir = /volume1/Paperless/media`, `consumptionDir =
/volume1/Paperless/consume`, the real directories, which `paperless-manage` (exporter, classifier,
sanity checker; it runs outside the units) sees too. `dataDir = /var/lib/paperless` (root fs, 0700:
the index holds document text). Nothing is copied from the container's `data/` (273 MB, it stays as the
rollback): the rehearsal showed its search index is rebuilt by the first start anyway (3.3 changed the
index schema) and its classifier pickle does not load under nixpkgs' scikit-learn, so the window
retrains it (8 s). `celerybeat-schedule.db` and logs start fresh. Export dir: `/volume1/Paperless/export`, the module's exporter stays
off as today (no export ran in the container either).

The module's tmpfiles rules for media and consume are dropped (`mkForce`): they would create those
directories on the empty mount point of an unmounted pool, and a paperless-owned directory below the
jonaa-owned share root trips tmpfiles' unsafe-path-transition check. The module's
`RequiresMountsFor=` on media/consume is replaced by `Requisite=volume1.mount` (the repo's rule: never
mount a pool an admin unmounted on purpose).

**Settings** carried over from the container's environment (non-secret, in `paperless.nix`):
OCR language `deu+eng`, mode `auto`, user args `{"optimize": 3}`, rotate pages, image DPI 300, max
image pixels 256 M, convert memory 4GB, filename format
`{{ created_year }}/{{ correspondent }}/{{ created }} {{ title }}` with remove-none, consumer
recursive + subdirs as tags + barcodes + ASN barcodes, ignore patterns `\.tmp$`, `^\.syncthing\.`
(v3 regexes), ignore dirs `#recycle`, URL/CSRF origin `https://paperless.abdinghoff.org`, trusted
proxies `172.16.0.0/12` (Traefik's docker address), 4 task workers × 2 threads. Time zone comes from
`time.timeZone`. Dropped: `OCR_LANGUAGES` (image-only: installs tesseract packs; nixpkgs has all of
them with `tesseractLanguages = null`, which also keeps the cached package), `DB*`, `REDIS` (the module), `TIKA*` (set explicitly: the Tika container and native Gotenberg, see below), `ADMIN_USER`/`ADMIN_PASSWORD` (the users are in the DB; the container's init only
created the admin if missing). DB-side settings (`paperless_applicationconfiguration`) come with the
restore.

**User and ownership.** Measured on the NAS (counts only):

| tree | today | after the window |
|---|---|---|
| `/volume1/Paperless` (share root) | `1000:10 0770` (storage.nix) | same, plus ACL `u:paperless:--x` (traverse only) |
| `media` | 667 entries, all `0:0`: 186 dirs 755, 471 files 644, 10 files 766 | `paperless:users`, modes unchanged |
| `consume` | `0:0 0775`, ACL `g:admin:rwx` + default (installer 04), empty | same, plus `u:paperless:rwx` + default |
| `export` | `0:0 0755`, empty | `paperless:users 0755` |
| `/volume2/docker/paperless/data` | 69 entries `0:0`, 273 MB | untouched (rollback) |

`paperless-prepare.service` (root, a `Requires=` of the scheduler, so it runs before every start;
its own unit because a refusal in `ExecStartPre=` would send the scheduler into its restart loop) sets the two ACLs, refuses to
start while media is not paperless-owned, and refuses without a `PAPERLESS_SECRET_KEY`. The chown is a
window step (`paperless-cutover.sh`, 667 + 1 entries, ~0 s in the rehearsal). Units run with `UMask
0022` (the module's 0066 would hide new documents from SMB).

SMB stays as today for everyone who has the share (`@Family`, `@admin`, `paperless`; Samba forces
`jonaa:admin` on all of them): media and export readable through the other bits, not writable; consume
writable through `g:admin`. Subdirectories the scanner creates in consume inherit the default ACL, so
paperless can delete what it consumed there. Proven in `tests/paperless.nix` with the real `samba.nix`
and `users.nix`: the `paperless` account puts a scan into `consume/Steuer/`, it becomes a document
with tag `Steuer` and is removed; jonaa reads old and new originals over SMB and can write neither
media nor export.

**Database.** The shared `services.postgresql` (immich.nix): `ensureDatabases` / `ensureUsers` add
`paperless` (owner of its database, peer auth over `/run/postgresql`) next to `immich`; Immich's
database, extensions and its assertion are untouched (NAS toplevel evaluated with both). Restore: the
container's `pg_dump --no-owner --no-privileges` as role `paperless` into the module's empty database.
Hold-back stamp `${postgresql.dataDir}/.paperless-db-restored` (`/var/lib/postgresql/18/`) on all four
units, same reasoning as Immich's (exists before `/var/lib/paperless` matters, dies with the cluster).
The scheduler's `preStart` runs the migrations; `TimeoutStartSec=15min` instead of 90 s, so a long one
is never killed half way.

**Secrets.** `PAPERLESS_SECRET_KEY` must stay the container's (sessions, signed share links/tokens).
`PAPERLESS_IGNORE_DATES` holds the household's birthdays: private, so it moves with the key. Both go
into one sops secret `paperless-env` (`secrets/nas.yaml`, recipients from `.sops.yaml`: surface + NAS),
an `EnvironmentFile` owned by `paperless` 0400 (`paperless-manage` sources it after `runuser`). Step 0
below copies them from the running container with `paperless-secret.sh`: ssh stdout → shell variable
→ `sops set --value-stdin`, single-quoted so bash and systemd read the same value (the check proves it
with a key full of `$ \ " # ! %` and backticks, reading it through `paperless-manage` and through a
transient unit with the same `EnvironmentFile=`). Without the secret the NAS build fails (sops-nix
checks the key exists in the file). The module would generate a random key whenever the env file has
none; `prepare` refuses to start then, and `preflight` compares both values with the container's by
sha256 without printing them. Nothing else is secret: no mail accounts, no social apps, DB and Redis
by socket. API tokens, sessions and user passwords live in the DB and come with the restore.

**Tika / Gotenberg.** Gotenberg is the module's native unit on loopback **3011** (jellystat's
container publishes 3000), with the flags `configureTika` would have set; `configureTika` itself is off.
**Tika stays a container**, not nixpkgs' 2.9.3 (end of life upstream, CVE-2025-66516, a critical XXE; nixpkgs has
no 3.x): `virtualisation.oci-containers` with the docker backend (the NAS's docker.nix), unit
`docker-tika.service`, image `apache/tika:3.2.3.0-full` **pinned by the registry's index digest**
(`sha256:21d8052d…`, read from the registry, nothing on the NAS touched), published only on
`127.0.0.1:9998`, all capabilities dropped, `Restart=always` on the unit (docker's own `--restart` cannot be
combined with the `--rm` the module uses; `systemctl stop` keeps it stopped, a crash, a dockerd restart or a
reboot brings it back). Paperless gets `PAPERLESS_TIKA_ENDPOINT`/`PAPERLESS_TIKA_GOTENBERG_ENDPOINT` from
`paperless.nix`. Step 1 pulls the image (about 340 MB compressed, needs the internet once). Gotenberg and
Tika are stateless, so they start with the deploy in step 1, not held back. Gotenberg's OpenTelemetry push
to `localhost:4318` is switched off (it logged an error every minute). The VM check loads the same image
offline (`dockerTools.pullImage` by the same digest) and proves that a docx cannot be consumed with the
container stopped and can with it running; what it cannot prove is the digest pin itself (a loaded image has
no registry digest, the check runs it by tag).

**Traefik.** File-provider router `paperless.yml`, written by the window after the container is gone
(its docker-label router with it): `Host(paperless.abdinghoff.org)`, `websecure`, middleware
`crowdsec` (the labels said `crowdsec@file`, same provider here), `certResolver:
letsencrypt-abdinghoff`, backend `http://host.docker.internal:28981`. Paperless listens on 0.0.0.0:28981
without a firewall opening: reachable from the docker bridges (`br-+`, trusted in network.nix) and
loopback, not from the LAN (today it had no host port at all). **brotli-block:** native python brotli in the
native closure is 1.2.1 (asserted), so `paperless-cutover.sh unblock-brotli` removes paperless from the
rule after Verify (Immich and Seerr stay in it), appends a dated comment line to the file and lists any
other comment that still names paperless (the file's prose is not rewritten blindly: fix those by hand).

**Backups** (`backup/backup.sh`, ships with step 1): the paperless dump is conditional like Immich's.
`paperless-db` running → `docker exec ... pg_dumpall` as before; containers stopped → `runuser -u
postgres -- pg_dump --create paperless` from the native cluster, but only when `documents_document`
has rows (the module's fresh database, or one a premature start migrated, never replaces the real
dump). Written to a tmp file, kept only if it succeeded and is non-empty. **A failed paperless dump now
fails the run** (pushed, `restic-status.json` "failed"): the DB is the only index of
`/volume1/Paperless/media`. After the cutover the DB lives on the root disk, in no snapshot and not in
`MAIN_SET`: `paperless.sql` is its only backup. `/volume1/Paperless` stays in `MAIN_SET`. Covered in
`backup/test.nix`: docker path, native path (and that it is only the paperless database), no DB, an
empty table, a broken dump, recovery. Immich's native dump is a `pg_dumpall` of the shared
cluster **with `--exclude-database=paperless`**, so `immich.sql` holds no paperless data and a paperless
failure is not blamed on Immich (tested with a marker table in the paperless database).

## Runbook

Everything below as root on the NAS, in a checkout of this repo at the deployed revision
(`P=hosts/nas/paperless-cutover.sh`), except step 0.

### Before the window (no downtime)

Gate: Immich's native week passed, STAGE-B order.

0. **Secrets** (Jona, on surface, repo root): `bash hosts/nas/paperless-secret.sh`. It refuses if
   `paperless-env` exists already, prints only the variable names. Commit `secrets/nas.yaml` in its own
   revision.
1. **Deploy** with `./paperless.nix` added to `imports` in `default.nix` (the backup change in the same
   deploy), **at a quiet time**: activation restarts `immich-server` once (the new database changes the
   shared `postgresql-setup`, which Immich is bound to; no data risk, Immich is unavailable for a few
   seconds). This pulls and starts the Tika container, starts Gotenberg and redis-paperless and creates
   the empty `paperless` database;
   the four paperless units are held back by the stamp, the containers keep running, the nightly backup
   still dumps through `docker exec`. Then `bash $P preflight` must print `preflight OK` except for the
   watchdog line (step 2).
2. **nas-watchdog**: remove `paperless` from the default `CRITICAL` list in
   `/volume2/docker/nas-watchdog/watchdog.py` (around line 72) and `docker restart nas-watchdog`.
   (The native units report through `onFailure=` / nas-notify.) `bash $P preflight` → `preflight OK`.

### Window (expected ~2 minutes, see Downtime)

Tell the household that scanning pauses for a few minutes (a scan dropped meanwhile stays in consume
and is consumed after the start). Then:

```
bash hosts/nas/paperless-cutover.sh window
```

It runs preflight again, then: containers `--restart=no`, stop `paperless`; live counts + `pg_dump` +
`pg_dumpall` into `/volume2/tmp/paperless-cutover` (size and `dump complete` checks); stop the other
four and rename `/volume2/docker/paperless/docker-compose.yml` to `docker-compose.yml.native-cutover` (a
stray `docker compose up -d` can then not start a second consumer on the same media); chown media/export (and checks nothing is left); restore and require
exactly the rehearsed number of restore errors and identical counts and stored-path digest; **stamp
last**; start; bounded wait (10 min) for the login page; all four units active, 0 pending migrations, no
document lost; retrain the classifier; write `paperless.yml` (aside, `chmod 644`, then renamed). The wait stops early when the scheduler or
`paperless-prepare` fails. Any failure stops it with `STOP:` and says how far it got: before the container
was stopped nothing changed; after the stamp the script has **stopped the four native units** again
(`paperless-scheduler`, `-task-queue`, `-consumer`, `-web`) and prints "native is STOPPED, run rollback --yes".
Do not retry blindly: Rollback, then "Retry".

`/volume2/docker/paperless/docker-compose.yml` keeps its new name until a rollback. After the cutover the
compose edit instructions in `services/paperless.md` are obsolete (the stack is no longer driven by
compose); update that file as described under "After a week".

### Verify

```
bash hosts/nas/paperless-cutover.sh verify
```

Expect: local 200, Traefik → host 200, public 200, brotli POST 403 (still blocked), version 3.3.4,
brotli 1.2.1, 0 pending migrations, `Watching /volume1/Paperless/consume` and no `PatternError`, all
units active, 0 media entries not owned by paperless, both ACL entries.

In the browser: log in with an existing account (the session cookie of the old instance may even
still work: same secret key), open a document's original and archive, full-text search, a saved
permission check (Ingo sees his documents). Scan one page from the scanner into consume and watch it
arrive, tags from the subdir. Then:

```
bash hosts/nas/paperless-cutover.sh unblock-brotli
systemctl start restic-backup.service
```

and check `/volume2/docker/restic/dumps/paperless.sql` (a few MB, starts with the `pg_dump` header,
not 0 bytes), `grep -A1 -- '-- dump paperless' /volume2/docker/restic/backup.log | tail -2` → ok,
`jq -r .result /volume2/docker/restic-status.json` → success. Until then the database has no backup
newer than `/volume2/tmp/paperless-cutover/paperless.sql`.

### After a week

Separate revisions: remove the containers from the compose stack and `/volume2/docker/paperless/{db,redis}`
(keep `data/` until you don't want the rollback any more), delete `/volume2/tmp/paperless-cutover`
(private dumps). Update `services/paperless.md` (the `docker exec` recipes become `paperless-manage` and
`sudo -u postgres psql -d paperless`; the health check becomes `journalctl -u paperless-consumer`).

## Rollback

```
bash hosts/nas/paperless-cutover.sh rollback --yes
```

**A rollback is lossy once native Paperless has been used.** The containers' database and files are exactly
as the window left them, so everything the native instance did since is not in them: new documents (their
files stay in `media` under the native names, unknown to the containers' DB), documents deleted or the
trash emptied, and renames by `FILENAME_FORMAT` after a metadata edit (the container's DB still points to
the old file names, which no longer exist), and consumed scans (removed from `consume` once imported). So
before it rolls back the script re-runs the checks the window recorded in `before.txt` (document count and
the digest of all stored file names) on the native database. **If they differ it refuses** (`REFUSED:`, with
the diff) unless `--discard-native-changes` is given; it also refuses when it cannot read the native
database or `before.txt`. Before discarding, export what is there:

```
paperless-manage document_exporter /volume1/Paperless/export/before-rollback-$(date +%F)
bash hosts/nas/paperless-cutover.sh rollback --yes --discard-native-changes
```

It then stops the four units (tolerating units that are not loaded, and verifying with `is-active`
that they are down), removes the stamp and `paperless.yml`, restores `brotli-block.yml` if
`unblock-brotli` ran, renames `docker-compose.yml.native-cutover` back, sets the containers back to
`unless-stopped` and starts them. The stamp path is fixed (no postgres query), so with
`--discard-native-changes` the rollback works with postgres down. Then put `paperless` back into nas-watchdog's `CRITICAL` list and restart it. The backup follows by
itself (container running → docker path). The containers' `data/` and `db/` were never written. The chown
stays (the root container does not care; it chowns `consume` to 0:0 at start and the ACLs stay).

**Retry after a rollback** (the script; not rehearsed against the live system):

```
bash hosts/nas/paperless-cutover.sh retry-reset --yes
bash hosts/nas/paperless-cutover.sh preflight
```

`retry-reset` refuses unless the containers run, the units are stopped and the stamp is gone (i.e. after
`rollback`). It drops and recreates the `paperless` database (`DROP DATABASE … WITH (FORCE)`, `CREATE
DATABASE paperless OWNER paperless` as the postgres user; **not** `systemctl restart postgresql-setup`,
which restarts Immich), removes `/var/lib/paperless/{src-version,celerybeat-schedule.db,classification_model.pickle}`
and empties `index/`, and keeps the (empty) `nixos-paperless-secret-key.env` and the sops secret. The
`src-version` matters: if the first attempt got as far as the migrations it says 3.3.4 and the scheduler's
`preStart` would skip `migrate` on the next start; preflight now refuses while it exists. Read
`/volume2/tmp/paperless-cutover/restore.err` before this if the restore was what failed; the window
overwrites the dumps, `rm -rf` the directory when everything is done (private data).

## Downtime

Measured: live `pg_dump` 0.23 s (5.75 MB; the window takes it and a `pg_dumpall` while the app
container is stopped), restore 1.3 s, start to login page 13.9 s (migrations + reindex), classifier
7.8 s. The chown is 668 entries (VM: 8 ms on tmpfs; the HDD array was not measured, still seconds).
`docker stop` of the app container takes up to 10 s. **About 40 s of machine time; budget ~2 minutes**
with the checks and the Traefik route. The public URL answers 404/502 between the container's stop
and `paperless.yml` (end of the window).

## What could go wrong

- **A generated secret key.** If `paperless-env` is missing or empty, the module's
  `paperless-secret-key` writes a random key to `/var/lib/paperless/nixos-paperless-secret-key.env`.
  `prepare` then refuses to start; `preflight` refuses while that file is non-empty. Fix the secret,
  delete the file, `systemctl restart paperless-secret-key`.
- **Native start on an empty DB** would migrate and claim the schema: the stamp holds all four units
  back; the window creates it last. The backup refuses an empty `documents_document`.
- **Permission denied** on media: the chown missed something (the window checks), or a restore of the
  share from a snapshot brought root-owned files back (`prepare` re-checks the media root only).
- **Containers come back after a reboot**: hence `docker update --restart=no`.
- **Duplicate router** if `paperless.yml` existed while the container ran: preflight refuses.
- **Tika container not pulled or down**: `docker-tika.service` pulls its image at the first start (step 1);
  without it office files and e-mails cannot be consumed (the VM check proves they fail) while PDFs and
  images keep working. Preflight refuses to start the window without it.
- **Pinned digest gone** from Docker Hub (very unlikely for a tagged release): the unit fails visibly (nas-notify);
  then pin a new digest deliberately.
- **Gotenberg's port 3011** taken by something new: gotenberg fails at deploy (step 1), visibly.

## Not rehearsed

- The window script itself against the live containers (its phases were rehearsed one by one: dump,
  restore, chown, start, counts); `preflight` was not run, it reads the container's secret.
- `paperless-secret.sh` (it needs Jona's age key; nothing here may see the value).
- The real chown on the HDD array, and the real share root/consume ACLs (the VM reproduces owners,
  modes and the installer's ACL on tmpfs; the check uses the real samba.nix).
- Real originals beyond the 5-document sample: the other 152 were placeholders.
- Traefik → host route and the public URL, the brotli-block edit, real SMB clients (Windows/macOS,
  the scanner hardware), the scanner's own SMB login as `paperless` (the check uses smbclient).
- Old sessions surviving the key carry-over (same key, so they should; not testable without it).
- `retry-reset`, the new rollback checks and the window's failure handler against the live system (they are
  exercised in a test harness with fake `docker`/`systemctl`/`psql`, not on the box).
