# Cutover notes: docker, backup, user units

What has to happen BY HAND for `docker.nix`, `backup/` and `user-services.nix`, for the cutover
runbook. Facts checked read-only on the UGOS box on 2026-11-01; re-check anything that smells stale.
No secrets here.

## Before the last UGOS shutdown

- **Remove the dropped containers**, in particular `firefox-app-1` (`restart: always`, UGOS appstore image
  `ugreen/firefox:v2`): the first dockerd on NixOS would start it. The others are stopped
  `unless-stopped` containers and stay stopped, but go anyway:
  `docker rm -f firefox-app-1 wyoming-canary wyoming_openai_onnx kokoro-onnx` (plus `wyoming-whisper` if one
  exists by then). Leave their compose dirs and images alone. **Never `docker system prune`** (images of the
  intentionally stopped containers), and nothing in the NixOS config prunes either.
- **Save a before-picture** to compare after the first dockerd start:
  `docker ps -a --format '{{.Names}}\t{{.Status}}\t{{.Image}}' | sort > ~/docker-before.txt`, same for
  `docker volume ls -q` and `docker network ls`. The named volumes are `firefly_firefly_db`,
  `firefly_firefly_upload`, `ghostfolio_gf_pg`, `immich_model-cache` (+ the three agent-bridge ones).
- **Rollback insurance for docker's metadata** (optional but cheap): the new dockerd (29.x, data written by
  26.1.0) may rewrite container/network metadata, and UGOS's 26.1 has to read it again if you roll back. As
  the very last UGOS step, with docker STOPPED (the boltdbs under `network/` and `volumes/` are live
  otherwise and the copy would be inconsistent; this stops every container):
  `systemctl stop docker.socket docker`, then
  `tar -C /volume2/@docker --exclude='*-json.log' -cf <somewhere on pool1>/docker-meta.tar image network containers volumes/metadata.db`.
  Restore (rollback to UGOS after NixOS docker touched them): stop docker and its socket, then
  `tar -C /volume2/@docker -xpf <that tar>` and start docker. Volume data and image layers are not rewritten
  by docker, so they need no backup.
- **Restic seed of the irreplaceable set**: the live seed (`restic-seed-irreplaceable.service`) makes one
  restic call per directory (Projects, Games/Saves, Archive/tm-geoshots, Resources). While it runs, the NixOS
  `restic-backup` skips its irreplaceable group (it logs the skip and writes `"irreplaceable_skipped": true`
  to status.json) and defers forget+check like it does for a running offsite copy; a hand-started
  `restic backup --tag seed ...` is recognised the same way. The seed snapshots are per directory, so they
  never become the parent of the 4-path group: the first nightly after the seed reads and hashes everything
  once (slow on the SMR disk, but dedup keeps the writes small). Give the seed `--host NAS` so its snapshots
  join the existing forget group.
- **Optional**: `sudo cat /root/.ssh/known_hosts` on UGOS (Hetzner Storage Box host key). Root's home dies with
  the reinstall; without it the first NixOS offsite copy pins the key on first contact (`accept-new`), so
  compare the fingerprint with Hetzner's docs if that matters to you.

## `~/.config/systemd/user` and the timer stamps: sort them BEFORE the first NixOS boot

- Files in `~/.config/systemd/user` shadow the units NixOS generates in `/etc/systemd/user`, and linger starts
  the user manager at the first boot. Do this as the last UGOS step (or from the installer with pool1 `@home`
  mounted): `mkdir ~/.config/systemd/user.ugos && mv ~/.config/systemd/user/* ~/.config/systemd/user.ugos/`
  (everything, including the `*.wants` directories and the `.bak-*` file; the dir is `root:root 0777+ACL`, the
  move works as jonaa).
- **Timer stamps** (`~/.local/share/systemd/timers/stamp-*.timer`, in /home, so they survive): a `Persistent=`
  timer whose last run is older than its latest elapse fires at once when the user manager starts. After a
  cutover that is a catch-up run in the middle of your verification, and security-watch does compose
  pull/up. `rm ~/.local/share/systemd/timers/stamp-security-watch.timer` for sure, and review the rest
  (`ls -l` there; on 2026-11-01: archive-embed, archive-watch, home-briefing-daily, plus ones of dropped or
  not enabled timers): a catch-up of archive-embed/-watch (long jobs, Arctic Shift) or of home-briefing-daily
  (the agent) is rarely wanted either. Without a stamp a timer just waits for its next elapse. The system
  timers (restic) are new on the fresh root and have no stamps.
- The same files get recreated by the project deploy scripts: archive-browser, home-briefing
  (`deploy/systemd/*`) and **audio2funscript `review/deploy.sh`** (it `cat`s `a2f-review.service` into
  `~/.config/systemd/user`). Those steps must go (the units are declarative now), otherwise the next deploy
  silently shadows the NixOS unit again.
- `~/.obsidian-sync/{run.sh,watchdog.sh}` and `~/.config/systemd/user/archive-browser-healthcheck.sh` are
  packaged in the repo (`user-scripts/`) and no longer used; leave or delete.
- **Do NOT recreate the root crontab hack** (`*/5 * * * * .../user-services-boot.sh`). linger plus
  mount-aware units replace it; `~/.local/bin/user-services-boot.sh` (+ `.bak-20260807`) and
  `~/.local/state/user-services-boot.log` are obsolete.

## Nix state in `/home` that dies with the old `/nix` (all of it dangles after the reinstall)

- `~/.nix-profile` -> `~/.local/state/nix/profiles/profile-4-link`: `rm ~/.nix-profile; rm ~/.local/state/nix/profiles/profile*`,
  then reinstall what was in it: `nix profile install github:laulauland/jj-hunk nixpkgs#noto-fonts-color-emoji`
  (+ `nixpkgs#nodejs_22` if you want node/npm in your interactive shell; **the atlas-sync unit does not need it**,
  it carries its own). `restic` is system-wide now (`environment.systemPackages` in `backup/`), skip it.
  `noto-fonts-color-emoji` is fonts: better as `fonts.packages` in base if headless Chromium (pf) needs it.
- **a2f-review profile** `~/.local/state/a2f-review/profile*` (a `nix-env --set` profile of the audio2funscript
  flake): `a2f-review.service` fails with 203/EXEC until rebuilt. The source `deploy.sh` shipped is still in
  `~/.cache/a2f-review/src`:
  `rm -f ~/.local/state/a2f-review/profile*; p=$(nix build --no-link --print-out-paths "path:$HOME/.cache/a2f-review/src#review") && nix-env --profile ~/.local/state/a2f-review/profile --set "$p" && systemctl --user restart a2f-review`
- **`result` links**: `/volume2/docker/media-encoder/result` (dangling; the unit runs `src/server.mjs` directly
  now, delete it), `~/projects/patreon-dl/result` (`nix build` again in that dir if you still use it).
- **`.venv`s** (`ls -l ~/projects/*/.venv/bin/python`): nothing to delete up front. base.nix enables
  `programs.nix-ld`, so the uv-managed CPython of archive-browser, home-briefing and stt-bench
  (`~/.local/share/uv/python/`) keeps running; the units only forbid uv to download new interpreters
  (`UV_PYTHON_DOWNLOADS=never`). venvs whose python symlink points into the old store (audiochan,
  fansly-downloader-ng, hotaudio, pawchive, pf) are noticed by uv and recreated on the next `uv run`.
  **If a unit fails on its venv, `rm -rf .venv` in that project and let uv recreate it** (needs PyPI; the
  unit's Nix python3 is the fallback interpreter).
- **TLS for those Pythons**: the uv CPython looks for `/etc/ssl/cert.pem` and a hashed `/etc/ssl/certs`; NixOS
  has neither, so every HTTPS call from home-briefing's collectors (stdlib urllib) would fail. Fixed in
  `user-services.nix` (an `/etc/ssl/cert.pem` link to the bundle, and `SSL_CERT_FILE` in the python units). If
  a manually started python still complains about certificates:
  `export SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt`.
- `~/.npm-global/bin/ob` (obsidian-headless, has the native addon `better_sqlite3.node` built on UGOS): run
  `nix shell nixpkgs#nodejs_22 -c ~/.npm-global/bin/ob --version` once; if the addon does not load,
  `npm i -g obsidian-headless` again with Nix node (needs python3 + a C++ toolchain in the `nix shell` if it
  builds from source). `ob`'s login/sync-setup state in `~/.config` survives.
- Node dev servers: if Vite/rollup native modules fail in the frontends, `rm -rf node_modules && npm ci` in
  `archive-browser/frontend` and `home-briefing/frontend`.

## First boot: docker

- **No masked first boot.** The arr stack runs as uid 1000 and must not start before the share roots of
  `/volume1` are `jonaa:admin 0770` again. The installer's step 04 fixes and checks them on the cleared pools
  before NixOS ever boots, and docker is ordered after `nas-roots-{volume1,volume2,home}.service` on every
  boot, so docker may start with the first boot. (The old way to hold it back, `systemd.mask=docker.socket
  systemd.mask=docker.service` typed with `e` at the boot menu, does not work: systemd-boot's editor is off,
  `hardware.nix`. The dry run's image starts docker only in a network namespace of its own, its step 07.)
- docker is `virtualisation.docker` with `data-root=/volume2/@docker`, `storage-driver=overlay2`, containerd
  snapshotter off. `docker.service` has `Requisite=` + `After=` on `volume1.mount volume2.mount home.mount`
  (NOT `RequiresMountsFor=`, which would MOUNT a pool you unmounted on purpose, e.g. for a `btrfs check`, as
  soon as anything touches the docker socket): the boot waits for the mounts, a later start fails fast while
  one is not mounted, and nothing mounts it for you. Second guards: `AssertPathIsMountPoint` on the three and
  `AssertPathIsDirectory` on the data-root (never a silent fresh docker). After you fixed a pool,
  `systemctl reset-failed docker.service docker.socket` in case systemd's start rate limit tripped, then
  `systemctl start docker`. Containers come back through their own restart policies. `docker info` must say
  `overlay2` / `/volume2/@docker`; compare `docker ps -a` with the before-picture.
- `hosts/nas/docker-test.nix` proves the mechanics in a VM on a btrfs data-root written by docker_25: images, a
  named volume, a created container and a running `unless-stopped` container are all found again by docker
  29, which starts within seconds. What it cannot prove: 26.1.0 itself (docker_25 is the nearest packaged
  major) and UGOS's system-containerd setup (the test's old daemon keeps its containerd state inside the
  data-root). The dry run settles those.
- **If the old data-root is not accepted** (daemon dies on start, or no images/containers listed): docker 29.9.1
  is what unstable ships, `docker_25` (25.0.16) is the only other major packaged
  (`virtualisation.docker.package = pkgs.docker_25`). Do not delete or prune anything under `/volume2/@docker`.
- **Dry run**: the first dockerd start brings back EVERY container with a restart policy that was running on
  UGOS (gluetun's VPN session, qbittorrent, ddns updating DNS, tailscale as `ugreen-nas`, traefik, crowdsec,
  ...), on whatever data-root it sees. On the dm-snapshot overlay that only dirties the COW file, but the
  network side effects are real. Keep `docker.socket`/`docker.service` disabled in the dry-run image until you
  want them, and only ever start them on the overlay, never with the real pools mounted rw.
- **No blanket `docker compose up -d` right after the cutover.** The plugin is Compose 5.x now (UGOS had
  v2.26.1); the `com.docker.compose.config-hash` it computes can differ, and `up` then RECREATES the container.
  Even `--no-recreate` creates missing services under the directory's project name, may recreate networks
  whose config hash changed, pulls missing images and prompts on a TTY. So `nas-cutover-first-boot` uses no
  compose at all: it `docker start`s exactly the containers that were Up in the before-picture and are not
  running. By hand, compare `docker compose config --hash '*'` against the label first.
- The daemon answers API >= 1.40 (26.1 answered >= 1.24). Only two containers talk to the socket: Traefik
  (negotiates) and nas-watchdog (raw, unversioned HTTP), so nothing should notice; if a client ever complains
  "too old", `virtualisation.docker.daemon.settings.min-api-version = "1.24"` restores the old floor.
- `restartIfChanged = false`: a switch that changes docker does NOT restart it. `systemctl restart docker` on
  purpose (it stops and restarts every container).
- `LimitNOFILE=1048576` on docker.service: dockerd's default soft limit is 1024 and every container would
  inherit it (UGOS containers inherited containerd's infinity).
- New log rotation (10m x 3) applies only to containers created from now on; existing ones keep their log config.
- Check `lsmod | grep -E '^(tun|wireguard)'` before blaming gluetun for a failing start.
- **Ports**: `docker.nix` opens the published container ports in the NixOS firewall (TCP 80 443 8090 8083 8080
  8085 9696 8989 7878 5055 8096 2283 3000 3333 8088 8089 10200 10301 10303, UDP 7359). Over IPv4 docker's DNAT
  bypasses INPUT, but over IPv6 the userland docker-proxy listens in the host namespace and the traffic does
  go through INPUT: without these, the AAAA / Fritz!Box pinhole (`::155`) path to Traefik would be dropped.
- **Needs the network/firewall owner**: containers reaching host services arrive on `br-*` interfaces. Traefik
  proxies `host.docker.internal:8082` (zellij web), so with the NixOS firewall on, 8082 must be accepted from the
  docker bridges, and any other container->host port likewise. The ports of the user services (archive-browser
  8234/5173, home-briefing 8244/5183, media-encoder 7788, a2f-review 8790) are NOT opened by these modules;
  network.nix has to.

## First boot: backup

- `restic.env` is not touched and still names the dead `RESTIC_BIN`; the scripts ignore it. `exclude.txt` is
  read from the repo now (`backup/exclude.txt`), `/volume2/docker/restic/exclude.txt` is dead: edit the repo copy
  (new downloader output dirs go there, see the note in the file).
- The restic units use `Requisite=` + `After=` on `volume1.mount volume2.mount` (the offsite copy only on
  `volume2.mount`) for the same reason as docker: a 03:30 run must not mount a pool an admin unmounted. The USB
  mount `mnt-tier1\x2dbackup.mount` is After= only, a missing disk is a graceful skip. docker is After= only
  too, so a deliberately stopped docker stays stopped (the dumps then WARN and the run goes on).
- Run `systemctl start restic-backup` once by hand and read `/volume2/docker/restic/backup.log`: the main set must
  say `using parent snapshot` (that is what `--host NAS` is for). The irreplaceable group has no parent (see the
  seed note above) and reads everything once.
- `restic-status.json` gained `backup_main_rc`, `backup_irreplaceable_rc` and `irreplaceable_skipped`;
  `backup_rc` is the folded code, and `latest_snapshot_*` / `snapshot_count` span both groups. `.verify-state`
  (days_unverified) carries over.
- Manual: `sudo restic-offsite-prune` (was `offsite-prune.sh`, no timer). The UGOS `btrfs-scrub` units are
  replaced by storage.nix's own `btrfs-scrub.service`/`.timer` (same name, monthly, both pools in the foreground).
- A failed restic run, or one refused because a pool is not mounted, is pushed to your phone
  (`OnFailure=nas-notify@%n.service`, notify.nix). backup.sh's soft cases (USB absent, deferral) still exit 0
  and only show up in `restic-status.json` / home-briefing.

## First boot: user units

- `systemctl --user list-unit-files` as jonaa should show enabled: archive-browser{-backend,-frontend}.service
  + .target + -healthcheck.timer, archive-{embed,enrich,watch}.timer, home-briefing{-backend,-frontend}.service +
  .target + -daily.timer, media-encoder, atlas-sync + -watchdog.timer, a2f-review, security-watch.timer and the
  built-in systemd-tmpfiles-clean.timer. Not enabled (declared): solar-gpu-waker, solar-gpu-check(.timer),
  kmm-download. `jellyfin12-watch` is dropped. `loginctl show-user jonaa -p Linger` must say yes (users.nix).
- First `nix develop` of each project flake downloads its dev shell (claude-code is unfree, the flakes allow it):
  expect minutes and a network need on the first start; `Restart=on-failure` rides it out.
- The archive-browser units get `jellyfin-ffmpeg` on PATH. UGOS's `/usr/bin/ffmpeg` was the UGOS media server's
  bundled `7.1.1-Jellyfin`; nixpkgs' jellyfin-ffmpeg is `8.1.3-1` (the family of the 8.1.2 inside the jellyfin
  container). The app warns that a different ffmpeg changes probe/loudness results, so expect small deltas
  on the first rescans and compare.
- home-briefing and security-watch units get the whole system profile (`/run/current-system/sw/bin`) first on
  PATH, the closest match to UGOS's `/usr/bin` (docker ps, curl, awk, flock, ...).
- The `/nix/var/nix/profiles/default` -> system nix symlink is a **compat shim** for project scripts that
  hardcode the Determinate path (home-briefing `deploy/run_brief.sh`, security-watch `deploy/run.sh`,
  audio2funscript `review/deploy.sh`). Fix those scripts to use `nix` from PATH, then delete the `tmpfiles` rule in
  `user-services.nix`.
- `a2f-review` still passes `--allowed-origins http://192.168.178.161:8790`: if the DHCP lease changes (not
  reserved yet), update it.
- The security-watch run uses `#!/usr/bin/env nix-shell` scripts (NIX_PATH is set in the unit) and recreates
  containers via `docker compose`: its first Sunday run after the cutover deserves a look at
  `~/projects/security-watch/data/run-<date>.log`.
- Do the usual: reboot twice, nothing manual may be needed (the point of dropping the cron hack).
