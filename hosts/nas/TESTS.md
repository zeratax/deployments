# NAS tests

All of them are flake checks (`hosts/nas/tests/default.nix`), built with the NAS's own nixpkgs
(input `nixpkgs-nas`). From the repo root:

```sh
nix build path:.#checks.x86_64-linux.nas-base -L        # one check
nix flake check path:.                                  # all, plus deploy-rs' checks
```

`path:` so that files jj has not put in git's index are seen. Each VM test imports only the
modules it is about, not the whole `nas` configuration; the full system is only built
(`nix build path:.#nixosConfigurations.nas.config.system.build.toplevel`).

| check | what it proves |
|---|---|
| `nas-base` | users.nix, storage.nix, samba.nix, recycle.nix, notify.nix on a replica of the disk stack (md1 RAID5 over 4 disks, md2, LVM, btrfs with the production UUIDs, names and labels, UGACL bit set with `ugreen-btrfstune`). With the bit set the box still boots to SSH, md/LVM assemble in stage 2 (a stray array is ignored), the pools are refused and nothing creates, starts on or remounts the empty mount points (timers, restarts, logins all refused), and Jona is told. Then the phase-4 flag clear: share/home roots fixed, ownership normalization with its revert record, Samba access matrix and modes, the recycle guard, LAN-only binding, `#recycle` retention (the VM clock set back 40 days and forward again, so ctimes really age: purged by ctime, never by mtime, grace period on the first run, `-xdev`, symlinks not followed), pushes for failed and refused units, btrbk, scrub, mdcheck, and a RAID5 that starts degraded in stage 2. |
| `restic-backup` | The ported UGOS scripts and units on tmpfs "pools" with the production paths: USB repo found and mounted by label, both path groups under host `NAS`, parent snapshots reused, DB dumps, exclusions (`#recycle`, `node_modules`), lock deferral for a running offsite copy or seed, the unverified-days limit, rc=3 as a warning, the offsite copy over sftp (a local sshd on :23), Requisite (a refused start mounts nothing), and failed/refused runs pushed. |
| `user-services` | jonaa's user units in a lingering user manager: they parse, are enabled exactly where UGOS had them, stay jonaa-only, refuse to start on empty pool mount points, find the tools they shell out to, and the archive-browser healthcheck and atlas-sync watchdog really restart a wedged service. Not the project flakes themselves (`nix develop` needs the network). |
| `docker` | docker 29 starts within seconds on a btrfs data-root written by docker 25 and finds images, a named volume, a created and an `unless-stopped` container; daemon.json, log rotation, `LimitNOFILE`; it refuses to start (and mounts nothing) without the pools or the data-root, the refusal is pushed, and the published ports are open for IPv4 and IPv6. |
| `fans` | Python unit tests, no VM: the UGOS curves, floor, ramping and the safety net (fancurve.py); the daemon against a fake sysfs (fanctl.py): takeover of `pwmN_enable`, the IT8613E's 0-at-255 read-back, fail-safe on any error, sd_notify, and the fail-safe pushes (once per episode, at most one an hour across restarts, never for heat, never blocking). |
| `dryrun` (not wired yet) | Lands with the dry-run revision after its review: the kexec image end to end, raw sha256 of every disk image unchanged. |

## What none of them can prove

The VMs have virtio disks and NICs and no UGREEN hardware, so the dry run (`hosts/nas/dryrun`,
its RUNBOOK) and the cutover have to show:

- **Fans:** that the out-of-tree `it87` binds the real IT8613E (`modinfo -n it87`), the channel map
  (pwm2 CPU, pwm3/pwm4 bays), real RPMs, and that the curves keep the disks cool under load. Also
  whether `drivetemp` reads spun-down disks without errors: if not, every spin-down would look like
  a sensor fault (full speed, and a push at most hourly).
- **LEDs:** not configured at all yet.
- **AQC113 NICs:** `atlantic`, the `lan0`/`lan1` rename by MAC, the static address, the `::155`
  token, Wake-on-LAN, the 10G link. `network.nix` is in no VM test.
- **UPS:** NUT against the real CyberPower, the 15 % shutdown, killpower, and the BIOS powering the
  box back on after an AC loss. `ups.nix` is in no VM test.
- **IT87 watchdog:** `it87_wdt` as `watchdog0`, pinged by systemd, and the reboot on a hang.
- **The real 38 TB pools:** the UGACL clear on the real superblocks, mount time on 31 TiB, the real
  modes and owners after the clear, the md bitmap and a real degraded array.
- **UGREEN quota trees** (objectids 208/209): stock btrfs mounting with them, and `balance`
  (untested anywhere, avoid it).
- **The rest of the real world:** docker 26.1.0 on UGOS's system containerd (the test uses docker
  25), real SMB clients (Windows, macOS), Home Assistant delivering a push (the tests use a fake),
  real SMART events (smartd's push is not exercised), the Hetzner Storage Box, the containers
  themselves, VAAPI on the iGPU, systemd-boot and boot counting, the disko layout of the system
  NVMe, and anything that takes hours (scrub on 38 TB, the SMR USB disk).
