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
  26.1.0) may rewrite container/network metadata, and UGOS's 26.1 has to read it again if you roll back.
  `tar -C /volume2/@docker --exclude='*-json.log' -cf <somewhere on pool1>/docker-meta.tar image network containers volumes/metadata.db`.
- **Restic seed of the irreplaceable set**: the NixOS `restic-backup` treats a running
  `restic backup --tag seed ...` like a running offsite copy (defers forget+check). For the first nightly to
  find the seed as its parent, seed with exactly `--host NAS` and the paths
  `/volume1/Projects /volume1/Games/Saves /volume1/Archive/tm-geoshots /volume1/Resources`. Note the nightly
  runs its own irreplaceable backup meanwhile (it does not skip while a seed runs), so on the SMR disk let the
  seed finish before the cutover if at all possible.
- **Optional**: `sudo cat /root/.ssh/known_hosts` on UGOS (Hetzner Storage Box host key). Root's home dies with
  the reinstall; without it the first NixOS offsite copy pins the key on first contact (`accept-new`), so
  compare the fingerprint with Hetzner's docs if that matters to you.

## `~/.config/systemd/user`: move it aside BEFORE the first NixOS boot

- Files in `~/.config/systemd/user` shadow the units NixOS generates in `/etc/systemd/user`, and linger starts
  the user manager at the first boot. Do this as the last UGOS step (or from the installer with pool1 `@home`
  mounted): `mkdir ~/.config/systemd/user.ugos && mv ~/.config/systemd/user/* ~/.config/systemd/user.ugos/`
  (everything, including the `*.wants` directories and the `.bak-*` file; the dir is `root:root 0777+ACL`, the
  move works as jonaa).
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
- **`.venv`s** (`ls -l ~/projects/*/.venv/bin/python`):
  - uv-managed Python under `~/.local/share/uv/python/` (**does not run on NixOS, no nix-ld**): archive-browser,
    home-briefing, stt-bench. `rm -rf .venv` in each BEFORE the units start; the units' `uv run` then rebuilds
    from the Nix python3 (`UV_PYTHON_PREFERENCE=only-system`, needs PyPI, first start takes a while).
  - symlink into the old store (uv notices the broken link and recreates it on the next `uv run`): audiochan,
    fansly-downloader-ng, hotaudio, pawchive, pf.
- `~/.npm-global/bin/ob` (obsidian-headless, has the native addon `better_sqlite3.node` built on UGOS): run
  `nix shell nixpkgs#nodejs_22 -c ~/.npm-global/bin/ob --version` once; if the addon does not load,
  `npm i -g obsidian-headless` again with Nix node (needs python3 + a C++ toolchain in the `nix shell` if it
  builds from source). `ob`'s login/sync-setup state in `~/.config` survives.
- Node dev servers: if Vite/rollup native modules fail in the frontends, `rm -rf node_modules && npm ci` in
  `archive-browser/frontend` and `home-briefing/frontend`.

## First boot: docker

- docker is `virtualisation.docker` with `data-root=/volume2/@docker`, `storage-driver=overlay2`, containerd
  snapshotter off; it refuses to start (`AssertPathIsMountPoint`) unless `/volume1`, `/volume2`, `/home` are
  mounts, and (`AssertPathIsDirectory`) the data-root exists. Containers come back through their own restart
  policies. `docker info` must say `overlay2` / `/volume2/@docker`; compare `docker ps -a` with the before-picture.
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
  Use `--no-recreate` (or `docker compose config --hash '*'` against the label) until you know.
- The daemon answers API >= 1.40 (26.1 answered >= 1.24). Only two containers talk to the socket: Traefik
  (negotiates) and nas-watchdog (raw, unversioned HTTP), so nothing should notice; if a client ever complains
  "too old", `virtualisation.docker.daemon.settings.min-api-version = "1.24"` restores the old floor.
- `restartIfChanged = false`: a switch that changes docker does NOT restart it. `systemctl restart docker` on
  purpose (it stops and restarts every container).
- New log rotation (10m x 3) applies only to containers created from now on; existing ones keep their log config.
- Check `lsmod | grep -E '^(tun|wireguard)'` before blaming gluetun for a failing start.
- **Needs the network/firewall owner**: containers reaching host services arrive on `br-*` interfaces. Traefik
  proxies `host.docker.internal:8082` (zellij web), so with the NixOS firewall on, 8082 must be accepted from the
  docker bridges, and any other container->host port likewise. Published container ports bypass the INPUT
  chain and need nothing.

## First boot: backup

- `restic.env` is not touched and still names the dead `RESTIC_BIN`; the scripts ignore it. `exclude.txt` is
  read from the repo now (`backup/exclude.txt`), `/volume2/docker/restic/exclude.txt` is dead: edit the repo copy
  (new downloader output dirs go there, see the note in the file).
- Run `systemctl start restic-backup` once by hand and read `/volume2/docker/restic/backup.log`: the main set must
  say `using parent snapshot` (that is what `--host NAS` is for). The irreplaceable group has no parent unless the
  seed matched (see above) and then reads everything once.
- `restic-status.json` gained `backup_main_rc` / `backup_irreplaceable_rc`; `backup_rc` is the folded code, and
  `latest_snapshot_*` / `snapshot_count` span both groups. `.verify-state` (days_unverified) carries over.
- Manual: `sudo restic-offsite-prune` (was `offsite-prune.sh`, no timer). The UGOS `btrfs-scrub` units are gone,
  `services.btrfs.autoScrub` in storage.nix replaces them.

## First boot: user units

- `systemctl --user list-unit-files` as jonaa should show enabled: archive-browser{-backend,-frontend}.service
  + .target + -healthcheck.timer, archive-{embed,enrich,watch}.timer, home-briefing{-backend,-frontend}.service +
  .target + -daily.timer, media-encoder, atlas-sync + -watchdog.timer, a2f-review, security-watch.timer and the
  built-in systemd-tmpfiles-clean.timer. Not enabled (declared): solar-gpu-waker, solar-gpu-check(.timer),
  kmm-download. `jellyfin12-watch` is dropped. `loginctl show-user jonaa -p Linger` must say yes (users.nix).
- First `nix develop` of each project flake downloads its dev shell (claude-code is unfree, the flakes allow it):
  expect minutes and a network need on the first start; `Restart=on-failure` rides it out.
- The `/nix/var/nix/profiles/default` -> system nix symlink is a **compat shim** for project scripts that
  hardcode the Determinate path (home-briefing `deploy/run_brief.sh`, security-watch `deploy/run.sh`,
  audio2funscript `review/deploy.sh`). Fix those scripts to use `nix` from PATH, then delete the `tmpfiles` rule in
  `user-services.nix`.
- Ports opened by `user-services.nix`: 8234, 5173, 8244, 5183, 7788, 8790. `a2f-review` still passes
  `--allowed-origins http://192.168.178.161:8790`: if the DHCP lease changes (not reserved yet), update it.
- The security-watch run uses `#!/usr/bin/env nix-shell` scripts (NIX_PATH is set in the unit) and recreates
  containers via `docker compose`: its first Sunday run after the cutover deserves a look at
  `~/projects/security-watch/data/run-<date>.log`.
- Do the usual: reboot twice, nothing manual may be needed (the point of dropping the cron hack).
