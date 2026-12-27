# Step B: containers → native NixOS modules

Starts only after step A (OS swap, containers unchanged) has survived three unattended reboots.
One service (or one tightly coupled group) per change. Each change follows the same shape:

1. **Version gate:** the nixpkgs version is ≥ the container's (never downgrade an app whose DB
   schema already migrated). If nixpkgs is behind, pin the container's image tag and wait, or
   override the package.
2. **Rehearse on a copy:** a NixOS VM test or a throwaway instance on the NAS with a *copy* of the
   state (btrfs reflink, sqlite `.backup()`, `pg_dump`), never the live data.
3. **Cut over:** stop the container (keep it, don't `rm`); copy/reflink its state into the native
   location; start the native unit; verify (API, UI, logs, clients).
4. **Rollback:** start the container again. Its data dir was never written to.
5. After a week without problems, remove the container and its old data (in a separate change).

App databases contain the *container* paths (`/data/...`, `/config/...`). Rather than rewriting
them, native units get the same paths in their own mount namespace via systemd `BindPaths=`
(e.g. Jellyfin sees `/data` = `/volume1/Media`), so the DB contents stay valid.

## Order and plan

| # | service | native target | state migration | notes / gate |
|---|---|---|---|---|
| 1 | tailscale | `services.tailscale` (TUN, `useRoutingFeatures = "server"`) | copy `/volume2/docker/tailscale/state` → `/var/lib/tailscale` (node identity `ugreen-nas`, serve config) | fixes the userspace-networking limits (tailnet IP becomes bindable). Same advertise flags. **Live since 2026-12-23** (`tailscale.nix`; `--hostname=ugreen-nas` is needed, the OS hostname is `nas`; tailscale0 not trusted, so the tailnet sees the LAN's ports) |
| 2 | ddns | small systemd timer (Hetzner Cloud API, A+AAAA per record) | none (stateless) | must verify the API response (filiparag's image doesn't, see vault ddns note); IPv6 from lan0 `::155` (network.nix). **Live since 2026-12-23** (`ddns.nix`: IPv4 from the Fritz!Box IGD, the acme tokens, read-back after each write, one push per failure/recovery) |
| 3 | Caddy replaces Traefik (+ CrowdSec, + Home Assistant on 443) | `services.caddy` + `security.acme` (lego `hetzner`, one credentials file per zone, no exec script) + `services.crowdsec` with the `crowdsec-firewall-bouncer` (iptables mode: the firewall stays iptables-nft with docker). **Live since 2026-12-05** (window done; cleanup = CADDY-CUTOVER.md step 10): `caddy.nix`, `crowdsec.nix`, `caddy-cutover.sh`, CADDY-CUTOVER.md | acme: fresh certs (DNS-01); crowdsec: fresh LAPI, re-enroll | routes from README § Traefik; `_acme-challenge.photos` CNAME delegation into dmnd.sh stays; drop `brotli-block` once all backends are fixed (Paperless brotli ≥ 1.2.1, nodejs_24 ≥ 24.22.1 in nixpkgs); LAN-only zellij `:8083` |
| 4 | wyoming piper, qwen3-asr | `services.wyoming.piper`, `services.wyoming.faster-whisper` (3.8.1, qwen3-asr backend) | model caches (copy) | qwen3 carries 3 local patches → overlay patch files; keep ports 10200/10303 |
| 5 | wyoming-onnx-asr (Parakeet, HA's primary STT) | own package (single-file wrapper + `python3Packages.onnx-asr` 0.12.0, onnxruntime) + systemd unit | model cache `./data/hf` | port 10301; keep the recording patch |
| 6 | ollama-embed | `services.ollama` (vulkan package, `OLLAMA_*` env, 127.0.0.1:11435, CPU/mem limits via systemd) | models dir | 0.34 → 0.40 (models compatible) |
| 7 | radicale | `services.radicale` | `data/collections` + htpasswd (bcrypt) | dir owned uid 2999 today → chown to radicale |
| 8 | arr stack | `services.{sonarr,radarr,prowlarr,sabnzbd,qbittorrent,seerr,unpackerr}`, all `user = "jonaa"`, `group = "admin"` (files on Media stay jonaa:admin) | reflink config dirs; `BindPaths=/volume1/Media:/data` | **Prowlarr gate** (2.6.5 < 2.7.0). VPN: replace gluetun with a WireGuard network namespace (ProtonVPN, NAT-PMP port-forward loop updating qBittorrent) for qbittorrent + sabnzbd only; the kill switch is "the netns has no other route". Hardest item in the stack |
| 9 | jellyfin | `services.jellyfin` (jellyfin.nix), user `jellyfin`, iHD/QSV, one bind per library | `jellyfin-cutover window`: reflink `config/` to `/volume2/docker/jellyfin-native/config`, new cache, ACLs on the libraries | 12.0 → 12.4 happens as a container bump first (2026-12-22/23, security session), so the native move is 12.4 → 12.4 with no DB migration in the same step; plugins (Moonbase, Media Bar, Intro Skipper) live in config; LAN clients use :8096 directly |
| 10 | immich | `services.immich` (+ ML openvino, redis), `services.postgresql` with VectorChord | `pg_dumpall` → restore into nixpkgs postgres (14 → 17/18, vectorchord 0.4.3 → 1.x: rehearse in a VM with the real dump); uploads stay at `/volume1/Media/Photos` via `mediaLocation` | 3.3.5 = 3.3.5 today; immich is version-locked by policy |
| 11 | paperless | `services.paperless` (+ tika/gotenberg via its options), shared postgres | `pg_dumpall` 18 → nixpkgs 18; `data/` reflink; media stays `/volume1/Paperless/media` | 3.1.3 → 3.3.4; finally runs as uid 1002 `paperless` instead of root (UGACL gone); consumer ignore-pattern regexes |
| 12 | jellystat | the upstream module `services.jellystat` (nixpkgs has one now) around `pkgs.jellystat` 1.1.12 | `pg_dump jfstat` (15 → shared postgres 18, restored into DB `jellystat`) | **Live since 2026-12-23** (`jellystat.nix`, cutover steps in the file): moved first for Node2Shell in the image's Node 26.8.1 |
| 13 | firefly-iii | `services.firefly-iii` (6.7.9) + `services.firefly-iii-data-importer`; FinTS importer has no package → package it (PHP) or keep it as an `oci-containers` entry | MariaDB 11.8 → nixpkgs MariaDB 11.4 needs `mysqldump`/restore (never reuse the datadir), or move to postgres | the importer cron (weekly `?automate=true`) → systemd timer |
| 14 | ghostfolio | own module around `pkgs.ghostfolio` (3.93.0) + redis + shared postgres | `pg_dump` 15 → shared postgres | |
| 15 | nas-watchdog, trmnl-collector | systemd services (python, stdlib / `requirements.txt`) | `data/`, config.yaml, `.env` → sops | watchdog's docker checks change once docker is gone |
| 16 | agent-bridge (ttyd, continuwuity) | `services.ttyd`, `services.matrix-continuwuity` — or leave it to the project (it's Jona's dev project) | project-owned | decide with Jona |
| 17 | docker itself | `virtualisation.docker.enable = false` once nothing needs it (or keep rootless podman for dev) | remove `/volume2/@docker` only after a final export | |

## Other step-B items

- **Homes onto NVMe** (2026-10-25; 2026-11-14: also consider `/nix` and `/var/lib` onto pool2, system disk is 128 GB):
  `/home/jonaa` only. Designed and in the config (`storage.nix`, `users.nix`, `samba.nix`, `user-services.nix`,
  `docker.nix`, `archive-browser.nix`, `backup/`, with VM tests), **not deployed yet**. A new pool2 subvolume
  `@home/jonaa` (under the plain directory `/volume2/@home`) is mounted at `/home/jonaa` *inside* pool1's `/home`, so
  every path stays the same and nothing in the home needs editing. `/home/ingo` stays the pool1 subvolume `@home/ingo`
  (nothing runs there, and Samba, docker and the archive units need pool1 anyway).
  Steps: move of-dl's downloads (`of-dl/run/data`, nearly all of the home's size; `du -sh` it) to an HDD location
  first, so only code, caches and config go to the NVMe; pre-copy with `btrfs send | receive` into `/volume2/@home/`;
  in a short window stop what uses
  the home, send the last delta, make the received snapshot the writable `/volume2/@home/jonaa`, move the old pool1
  subvolume aside, leave an empty `root:root 000` directory at pool1's `@home/jonaa` (the mount point: with the NVMe
  mount missing nothing can write into the HDD there), deploy, start. Snapshots: daily on pool2 (`home-jonaa`, 30 days;
  pool1's btrbk drops it, ingo's stays); restic reads the home as `/volume2/@home/jonaa` (the old path group stops
  rotating, so its last snapshots need a one-off `restic forget`).
  Without the NVMe mount: the user manager, docker and the archive units refuse (Requisite + asserts), jonaa's SMB home
  is access denied, ingo's home and the pool1 shares carry on.
- **`/volume2/docker` → subvolume** so pool2 service state can be snapshotted per service (reflink copy, rename).
- UGOS leftovers on the pools: `@snapshot` (old UGOS snapshots, delete after the burn-in),
  `@appstore`, `@aiconsole`, `@exif`, `@search`, `@thumbnail`, `@video_web`, `@upload`, `@uninstall`,
  `@FileManager`, `@version_explorer_cache`, `@claude-backup-*`, the inert `system.ugacl_self` /
  `ug.*` xattrs.
- Restic: once a service is native, its dump in `backup.sh` changes from `docker exec` to the native
  socket; then consider `services.restic.backups` instead of the ported script.
