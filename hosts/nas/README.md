# nas: UGOS Pro → NixOS

UGREEN DXP8800 Plus. Plan and background: vault `hosts/nas/NixOS migration.md`
(phases 0–6). This file holds the **measured facts** the config is built from
(surveyed on-box 2026-11-01) and the decisions taken. No secrets here; secrets are
referenced by path only.

## Decisions (2026-11-01)

- **Two-step cutover.** Step A swaps the OS and keeps every container exactly as
  it is (same images, same data, Traefik untouched). Step B then moves services to
  native NixOS modules one at a time, each with its own test and rollback.
- **Dry run via kexec** from running UGOS (no USB stick): see `dryrun/`. The phase-4 cutover runs
  the same way, from a RAM installer with the same safety layers: see `installer/` and its RUNBOOK.
  Disks are read-only; `btrfstune --ugacl 0` only ever runs on a dm-snapshot
  overlay. Any reboot returns to UGOS.
- **nixpkgs: nixos-unstable** for this host (→ 26.11 once released). 26.05 would
  *downgrade* Jellyfin (10.11 vs 12.0), Immich (2.7 vs 3.3.5) and Paperless
  (2.20 vs 3.1.3), which breaks their already-migrated databases.
- **Caddy replaces Traefik** in step B (certs via `security.acme`/lego DNS-01,
  CrowdSec via the firewall bouncer, so no Caddy plugins are needed).
- **Dropped, not migrated:** Firefox VNC (UGOS app-store image), the stopped STT
  experiments (wyoming-whisper, wyoming-canary, kokoro + its wyoming bridge),
  NFS (no exports), libvirt (0 VMs), UGOS appliance daemons.
- **Backup gap closed before cutover:** Projects, Games/Saves,
  Archive/tm-geoshots, Resources go into restic (USB + Hetzner).
- **Backups (2026-11-03):** the USB repo gets both sets nightly, as two path groups: the main set
  (home, Photos, Paperless, docker) and the irreplaceable set (the four trees above). Hetzner gets
  the main set by the weekly `restic copy` (every USB snapshot not tagged `irreplaceable` or
  `seed`) and the irreplaceable set by its own nightly `restic backup` straight from pool1
  (`restic-offsite-irreplaceable`, 01:30), one snapshot per tree, host `NAS`, continuing the
  one-off direct upload started on UGOS. Why: the two repos have different chunker polynomials.
  `restic copy` keeps blob ids, so copies dedupe; a direct backup chunks anew and does not dedupe
  with copied snapshots of the same data, so copying that set as well would store it twice.
  Hetzner's prune (the copy's, and `restic-offsite-prune`) waits while a direct run is going or its
  last run left a tree unfinished: it would delete what that tree had uploaded. Alarms: a direct
  run is stopped and pushed after 4 days; the copy fails (pushed) when no direct run has completed
  for 8 days, and when a forget/prune fails; a copy without the USB disk is pushed as a warning.
  `backup/sets.sh`, `backup/offsite-direct.sh`, `backup/offsite-copy.sh`.
- **`#recycle`:** emptied 30 days after the delete (by ctime), what UGOS left in
  the bins 30 days after the cutover; a tree moved into a bin by hand waits as a
  whole until it has been quiet for 30 days (`recycle.nix`).

## Hard safety rules (for every agent touching this host)

1. **Never** point disko, `mkfs`, `wipefs`, `sgdisk`, `parted`, `mdadm --create`,
   `pvcreate`/`vgcreate`/`lvcreate` or `btrfstune` at a data device. The only disk
   disko may ever touch is the system NVMe, addressed by its full by-id path.
2. Device names (`sda`, `nvme0n1`) are **not stable** here: the two NVMe disks
   swapped names between boots. Use by-id / UUID / label only.
3. `btrfstune --ugacl` runs on the real pools exactly once, in phase 4, after the
   dry run passed and the backups are verified. Before that, only on overlays or
   scratch images.
4. Nothing may start that writes into `/volume1`/`/volume2`/`/home` unless that
   pool is actually mounted, and nothing may mount a pool as a side effect:
   `Requisite=` + `After=` on the mount units, never `RequiresMountsFor=` (which
   would remount a pool an admin took down on purpose; see `storage.nix`). An
   empty mount point looks like "all media deleted" to Sonarr/Radarr/Jellyfin.

## Hardware

| Part | Detail |
|---|---|
| Board | `DXP8800 Plus`, BIOS 5.27 (2024-05-11), UEFI, Secure Boot off |
| CPU / RAM | i5-1235U (Alder Lake-UP3), 32 GiB |
| iGPU | `8086:4628` UHD (i915; xe also loaded on UGOS). VAAPI/QSV for Jellyfin, OpenVINO for Immich ML, Vulkan for Ollama |
| NIC eth0 (used) | AQC113 10G `atlantic`, MAC `6c:1f:f7:a8:7e:40`, PCI `0000:58:00.0` (predictable name `enp88s0`). UGOS name; NixOS calls it `lan0` (`network.nix`) |
| NIC eth1 (down) | AQC113 10G, MAC `6c:1f:f7:a8:7e:41`, PCI `0000:57:00.0`. NixOS: `lan1` |
| SATA | 2× ASMedia ASM1164 AHCI |
| System NVMe | `nvme-YSO128GTLCW-E3C-2_511250701135012045` (119.2 GiB = 250069680 sectors, Phison PS5013-E13). UGOS lives here; the only install target |
| Boot (2026-11-02) | UEFI; BootOrder `0002` only: `Boot0002* debian` = `\EFI\debian\shimx64.efi` on the system NVMe's p1 (PARTUUID `99009e79-d999-a659-32e5-993bfb698a01`); `Boot0000 Windows Boot Manager` is a firmware VenHw entry. `/sys/firmware/efi/runtime-map` exists, so a kexec hands EFI runtime on (the installer's 00 checks it) |
| Data NVMe | `nvme-WD_BLACK_SN850X_4000GB_25444M802582` → p2 = md2 member |
| HDD ×4 | `ata-ST16000NE000-3UN101_{WVT0MSDS,WVT0MY7R,WVT0MSC6,WVT0NCMZ}` (IronWolf Pro 16 TB) → p2 = md1 members |
| USB backup | `ata-WDC_WD50NMZW-59BCBS0_WD-WX42D7185X1C` (WD Game Drive, SMR, usb-storage BOT, queue depth 1) |
| UPS | CyberPower, reports `CP900EPFCLCD` (540 W) via NUT (lsusb names it "CP1500 AVR"), USB `0764:0501`, `usbhid-ups` |
| Super I/O | ITE IT8613E. UGOS: `ug_it86x_cpufan` + `/usr/sbin/hwmonitor`; `/proc/it86/startup` = `power off` (AC-loss behaviour). No fan hwmon under UGOS |
| LEDs | HT32F52231 MCU at i2c `0x3a` (`leds_mcu_68a88`); 8 disk + power + network |
| Watchdog | `watchdog0` = **IT87 WDT, armed**, 1200 s; UGOS systemd: `RuntimeWatchdogSec=20min`, `RebootWatchdogSec=2min`, `KExecWatchdogSec=off`. `watchdog1` = iTCO (inactive) |

Each HDD and the data NVMe carry a 15.3 GiB **p1 with PARTLABEL `UGREEN-PRO`**
(no filesystem, no md superblock). Leave them alone.

## Storage stack

```
4× HDD p2 ─ md1 RAID5 ─ PV ─ VG ug_8EE69B_1764234679_pool1 ─ LV volume1 ─ btrfs "pool1" → /volume1 (+ /home = subvol @home)
SN850X p2 ─ md2 RAID1 (1 leg) ─ PV ─ VG ug_8EE69B_1764613608_pool2 ─ LV volume1 ─ btrfs "pool2" → /volume2 (+ /home/jonaa = subvol @home/jonaa, mounted inside pool1's /home, once the home move is deployed: STAGE-B.md)
USB p1 ─ btrfs "tier1-backup" (restic repo in ./restic)
```

| | md1 | md2 |
|---|---|---|
| Array UUID | `164583b8:e16c884d:005d2c82:91bbdc04` | `fb3d12fc:aa3e0f6b:8b45542f:e2c01069` |
| Level | raid5, 4 devices, 64K chunk, left-symmetric, internal bitmap | raid1, 1 device |
| Superblock | 1.2, name `NAS:UGREEN-DATA-x86_64-53AA08` (**same name on both**, so assemble by UUID) | same |

| btrfs | fs UUID | label | incompat_flags |
|---|---|---|---|
| pool1 (`/dev/mapper/ug_8EE69B_1764234679_pool1-volume1`) | `61f5bbb2-4833-496b-875c-7758e10f8910` | pool1 | `0x4000000000000361` (UGACL bit 62) |
| pool2 (`/dev/mapper/ug_8EE69B_1764613608_pool2-volume1`) | `b5b06d4e-7faf-427e-a517-2646c340ce1a` | pool2 | `0x4000000000000361` |
| USB | `a7b6f2a4-7b44-44f6-bcfd-96b1fe970c1d` | tier1-backup | `0x361` (stock) |

Superblock copies (read with O_DIRECT, read-only, 2026-11-03): all three copies (64 KiB,
64 MiB, 256 GiB) of both pool LVs end in `10 6f 9c ba 01 00 00 00`, UGREEN's `s_ugacl_magic`
0xBA9C6F10 and `s_archive_version` 1 in the last 8 bytes of each 4 KiB copy. `ugreen-btrfstune
--ugacl 0` zeroes them, `--ugacl 1` writes exactly these back (the installer checks every copy
before and after; `dryrun/facts.nix` `ugaclTail`).

UGOS mount options: pool1 `rw,relatime,ugacl,space_cache=v2,subvolid=5`; `/home`
= pool1 `subvol=/@home`; pool2 adds `ssd,discard=async`. Quotas (qgroups) are on
and "inconsistent" on pool2. LVs fill their VGs (0 free extents).

pool1 subvolumes: `Media`(260) `@snapshot`(262) `Projects`(268) `Resources`(269)
`Paperless`(270) `@home`(271) `@home/jonaa`(272) `@home/ingo`(273) `Archive`(274)
`Games`(277), plus UGOS snapshots under `@snapshot/{share_folder,home_folder}/…`
(167 subvols in total). pool2: `Unsorted`(256) `@nix`(258) and one old snapshot;
**`/volume2/docker` is a plain directory, not a subvolume.**

Homes in the NixOS config (`storage.nix`; the home move is in the repo but not deployed yet, STAGE-B.md): `/home` stays
pool1's subvolume `@home` and keeps ingo's home, the subvolume `@home/ingo`. jonaa's home becomes a pool2 subvolume
`@home/jonaa` (under the plain directory `/volume2/@home`), mounted at `/home/jonaa` inside pool1's `/home`; the
pool1 `@home/jonaa` is then only an empty `root:root 000` directory, the mount point (with the NVMe mount missing
nothing can write into the HDD there). Snapshots (btrbk, `@btrbk` on each pool): pool1 daily, 30 days, for five share
subvolumes (not Media) and `@home/ingo`; pool2 daily, 14 days, for the top level and `Unsorted`, and 30 days for
`/volume2/@home/jonaa` (nested subvolumes are not part of the top-level snapshot).

Share roots are `d---------+ root:root` (access only via the `system.ugacl_self`
xattr + `ugacl_vfs.ko`); contents are plain POSIX, mostly `jonaa:admin 0770`.
After the flag clear the roots need new owner/mode, see `samba.nix`.

## Users and groups (numeric ids are load-bearing: 38 TB of files are owned by them)

| user | uid | primary group | groups | shell (UGOS) |
|---|---|---|---|---|
| jonaa | 1000 | admin (10) | users, docker, ughomeusers, Family | bash |
| ingo | 1001 | users (100) | ughomeusers, Family | nologin |
| paperless | 1002 | users (100) | — | nologin |
| homeassistant | 1003 | admin (10) | users | bash |

Groups: `admin`=10, `users`=100, `ughomeusers`=133, `Family`=1000,
`docker`=121 (only matters on UGOS), `video`=44/`render`=105 on UGOS (device nodes
only, not on the pools). Homes: `/home/jonaa` (0700), `/home/ingo` (`ingo:admin
0770`). `homeassistant` has no home dir and is in `invalid users` on every share.

## Network

- eth0 (UGOS; `lan0` on NixOS, static) DHCP from the Fritz!Box (lease `192.168.178.161`, reserved for the MAC in the Fritz!Box: confirmed 2026-11-02), gw/DNS
  `192.168.178.1`. IPv6 SLAAC on the Telekom prefix; the Fritz!Box pinhole expects the
  interface-ID **`::155`** (the UGOS `ip token` hook has lapsed: today the token is `::`).
- hostname `NAS`; Samba netbios `NAS` / alias `nas`; mDNS `nas.local` is used (media-encoder).
- Tailscale node `ugreen-nas` (`100.125.118.118`, tailnet `pigeon-carp.ts.net`), containerized,
  userspace networking. `tailscale serve`: `:443`→`127.0.0.1:8008` (agent-bridge homeserver),
  `:5173`→`5173` (archive-browser frontend), `:8443`→`7681` (ttyd), `:8444`→`5173`.
- SSH: `jonaa`'s `~/.ssh/authorized_keys` has `cert-authority,principals="jonaa" <ABDINGHOFF SSH CA>`
  (CA pubkey in vault `reference/Network.md`). UGOS forces `/etc/ssh/force_command.sh` and
  `PermitRootLogin no`. Host keys (ed25519/ecdsa/rsa) in `/etc/ssh/`: keep them across the
  reinstall (known_hosts everywhere, and the sops age recipient derives from the ed25519 one).

### Listening services (UGOS, 2026-11-01)

Host: 22 ssh · 139/445 smbd · 137/138 nmbd · 3493 upsd (**Home Assistant .181 is a NUT client**) ·
5353 avahi · 3702/5355 wsdd2 · 7788 media-encoder · 8234/5173 archive-browser ·
8244/5183 home-briefing · 8790 a2f-review · 8082 zellij web. UGOS-only (dropped):
nginx 5443/9443/9999, rpcbind/NFS (no exports), upnpd, discovery_serv, nas_agent, dnsmasq
for libvirt, redis on ::1.

Docker-published: 80/443/8090/8083 traefik · 8080/8085 gluetun (qBittorrent/SABnzbd) ·
9696 prowlarr · 8989 sonarr · 7878 radarr · 5055 seerr · 8096 + 7359/udp jellyfin ·
2283 immich · 3000 jellystat · 3333 ghostfolio · 8088 firefly · 8089 fints-importer ·
10200 piper · 10301 onnx-asr (Parakeet, HA's primary STT) · 10303 qwen3-asr ·
127.0.0.1:11435 ollama-embed · 127.0.0.1:8008/7681 agent-bridge · (5888/5999 firefox: dropped).

## Containers (docker 26.1.0, overlay2, data-root `/volume2/@docker`)

| stack (compose dir) | containers | version | state / data |
|---|---|---|---|
| `/volume2/docker/arr-stack` | gluetun (ProtonVPN WG, CH, port-forwarding), qbittorrent, sabnzbd, prowlarr, sonarr, radarr, jellyseerr (seerr), unpackerr | qBit 5.2.3, SAB 5.1.3, Prowlarr 2.7.0.5723, Sonarr 4.0.20.3014, Radarr 6.4.4.10685, Seerr 3.5.1, unpackerr 1.0.1 | `./<app>` config dirs; media `/volume1/Media` as `/data` (qBit `/data/torrents`, SAB `/data/usenet`); PUID 1000 / PGID 10 |
| `…/arr-stack/trmnl-plugin-servarr/collector` | trmnl-collector | master | config.yaml |
| `/volume2/docker/jellyfin` | jellyfin | 12.0 (pinned major) | `./config`, `./cache`, `/volume1/Media`→`/data`, `/dev/dri` |
| `/volume2/docker/immich` | immich_server, immich_machine_learning (openvino), immich_postgres (pg 14.19 + vectorchord 0.4.3 + pgvector 0.8.1), immich_redis (valkey 8) | v3.3.5 (`IMMICH_VERSION=v3`, floating major!) | uploads `/volume1/Media/Photos`→`/data`, db `./postgres`, ML cache = named volume `model-cache` |
| `/volume2/docker/paperless` | paperless (+db pg 18.4, redis 8, gotenberg 8.25.1, tika 3.2.3.0) | 3.1.3 (`:latest`!) | `./data`, `/volume1/Paperless/{media,export,consume}`; runs as root (UGACL workaround) |
| `/volume2/docker/jellystat` | jellystat + pg 15.19 | 1.1.12 | data in db `jfstat` (not `jellystat`!) |
| `/home/jonaa/firefly` (+override) | firefly app, mariadb 11.8.8, fints-importer, fints-cron (exited) | firefly 6.6.6 | **named volumes** `firefly_upload`, `firefly_db`; `fints-config/volksbank.json` |
| `/volume2/docker/ghostfolio` | ghostfolio, pg 15.19, redis 7 (created from old `/home/jonaa/ghostfolio`) | 3.69.0 | **named volume** `gf_pg` |
| `/volume2/docker/radicale` | radicale | latest | `./config` (htpasswd), `./data` |
| `/volume2/docker/traefik` | traefik (local build, 3.7.8) | | `./letsencrypt/acme.json`, `./config/*.yml`, `./scripts/hetzner-abdinghoff.sh` |
| `/volume2/docker/crowdsec` | crowdsec 1.8.1 | | reads traefik access log |
| `/volume2/docker/ddns` | ddns-dmnd, ddns-abdinghoff (`filiparag/hetzner_ddns:1.0.0`) | | dmnd.sh: media/sonarr/radarr/seerr; abdinghoff.org: photos/paperless/dav (A+AAAA) |
| `/volume2/docker/tailscale` | tailscale 1.102.3 (host net, userspace) | | `./state` |
| `/volume2/docker/nas-watchdog` | nas-watchdog (python:3.12-slim, pid+net host, docker.sock) | | `watchdog.py`, `.env` |
| `/volume2/docker/ollama-embed` | ollama 0.34.4 (Vulkan iGPU) | | `./data` models |
| `/volume2/docker/wyoming-{onnx-asr,piper,qwen3-asr}` | Parakeet (onnx-asr 0.12.0, local build + patched wrapper), piper (wyoming-piper 2.5.2), qwen3-asr (rhasspy wyoming-whisper 3.8.1 + 3 local patches) | | `./data` model caches, `/volume2/docker/voice-recordings/*` |
| `~/projects/agent-bridge` | agent-bridge-ttyd (running), agent-bridge + continuwuity homeserver (exited) | | user project |

Traefik routes (all with the crowdsec middleware): `media.dmnd.sh`→jellyfin:8096 (+X-Robots-Tag,
X-Forwarded-Proto, flush 0) · `sonarr.dmnd.sh` · `radarr.dmnd.sh` · `seerr.dmnd.sh` · `photos.abdinghoff.org`→immich:2283
(cert lives under the dmnd.sh resolver via the `_acme-challenge.photos` CNAME delegation) ·
`paperless.abdinghoff.org`→8000 · `dav.abdinghoff.org`→radicale:5232 · `:8083`→`https://host:8082` zellij
(LAN+tailnet only) · dashboard `:8090`. Temporary `brotli-block.yml` (Node2Shell stopgap). Stale certs:
`jellystat.dmnd.sh`, `zellij.dmnd.sh`. Unused `letsencrypt-ip` resolver.

## systemd units

Root (UGOS, scripts in `/volume2/docker/restic/`, root-only): `restic-backup.timer` 03:30 daily
(`backup.sh`: USB by label, pg_dumpall ×3 via `docker exec`, sqlite backup of archive.db, backup,
forget 7d/4w/6m, check 2 %, `/volume2/docker/restic-status.json`), `restic-offsite.timer` Sun 04:30
(`offsite-copy.sh`: `restic copy` → Hetzner SFTP :23), `btrfs-scrub.timer` monthly. Root crontab:
`*/5 user-services-boot.sh` (the UGOS boot-order hack; disappears on NixOS).
(`offsite-rsync.sh` is a dead alternative; don't port it.)

jonaa user units (`~/.config/systemd/user`, linger): `archive-browser{-backend,-frontend}` (+target,
`-healthcheck.timer` 1 min), `archive-{embed,enrich,watch}.timer`, `home-briefing{-backend,-frontend}`
(+target, `-daily.timer` 05:30), `media-encoder`, `atlas-sync` (+`-watchdog.timer`), `a2f-review`,
`security-watch.timer` (Sun 10:00), `systemd-tmpfiles-clean.timer`. Present but **not enabled**:
`solar-gpu-waker`, `solar-gpu-check.timer`, `jellyfin12-watch.timer`, `kmm-download`. They hardcode
UGOS paths (`/nix/var/nix/profiles/default/bin/nix`, `/usr/bin/python3`) and nix-profile store paths
that do not survive the reinstall.

## Samba (rendered by UGOS from its DB into `/etc/samba/smbshare.conf`)

| share | path | valid users | write list | recycle |
|---|---|---|---|---|
| personal_folder | `%H` | @ughomeusers | (writeable) | yes |
| Media | /volume1/Media | @admin paperless @Family | same | no |
| Paperless | /volume1/Paperless | @Family @admin paperless | same | yes |
| Archive | /volume1/Archive | @admin | @admin | yes |
| Games | /volume1/Games | @admin | @admin | yes |
| Projects | /volume1/Projects | @admin paperless | same | yes |
| Resources | /volume1/Resources | @admin paperless | same | yes |
| Unsorted | /volume2/Unsorted | @admin paperless (ingo invalid) | same | no |
| tier1-backup | /mnt/@usb/sde1 | *(any authenticated user, writeable)* | | no |

All shares: `invalid users = nobody homeassistant`, `vfs objects = catia fruit streams_xattr
[recycle] full_audit ug_xattr_filter`, `skip smb perm = yes` (UGOS-specific). Global: standalone,
`passdb backend = smbpasswd` (`/etc/samba/smbpasswd`), SMB2_02–SMB3, `ntlm auth = ntlmv2-only`,
create/dir mask 0660/0770 forced, `admin users = @admin`.

## NUT

`MODE=netserver`, `[ups0] driver=usbhid-ups port=auto ignorelb override.battery.charge.low=15`,
`LISTEN 0.0.0.0 3493`, upsd user `nut` (upsmon master; password in `/etc/nut/upsd.users`, needed by
Home Assistant). UGOS upsmon has `MINSUPPLIES 0`, so **it never shuts the NAS down**; notifications go
through UGOS's `upssched`/`ups_tool`.

## Versions: container vs nixos-unstable (2026-11-01)

Equal or newer in nixos-unstable: Jellyfin 12.4 (≥12.0), Immich 3.3.5, Paperless 3.3.4, Seerr 3.5.1,
Sonarr 4.0.20.3014, Radarr 6.4.4.10685, qBittorrent 5.3.0, SABnzbd 5.1.3, Tailscale 1.104.1,
CrowdSec 1.8.1, wyoming-piper 2.5.2, wyoming-faster-whisper 3.8.1, Ollama 0.40.4, firefly-iii 6.7.9,
ghostfolio 3.93.0 (package, no module), jellystat 1.1.12 (package, no module).
**Behind:** Prowlarr 2.6.5.5623 (container 2.7.0.5723: pin or wait), unpackerr 0.16.1 (container
1.0.1; stateless), MariaDB 11.4 (container 11.8 → dump/restore, never reuse the datadir).
**Not in nixpkgs:** wyoming-onnx-asr module (python `onnx-asr` 0.12.0 is), trmnl-collector,
firefly FinTS importer. Watch: nodejs_24 is 24.21.0 (< 24.22.1, Node2Shell) in unstable today.
