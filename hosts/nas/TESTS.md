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
| `nas-base` | users.nix, storage.nix, samba.nix, recycle.nix, notify.nix on a replica of the disk stack (md1 RAID5 over 4 disks, md2, LVM, btrfs with the production UUIDs, names and labels, UGACL bit set with `ugreen-btrfstune`). With the bit set the box still boots to SSH, md/LVM assemble in stage 2 (a stray array is ignored), the pools are refused and nothing creates, starts on or remounts the empty mount points (timers, restarts, logins all refused). Then the phase-4 flag clear: share/home roots fixed, ownership normalization per owner (ingo's home to ingo) with its revert record, Samba access matrix and modes, the scanner writing into Paperless/consume only through 04's ACL (also after a chown to 0:0, as Paperless does at every start), the recycle guard, LAN-only binding, btrbk, scrub, mdcheck, and a RAID5 that starts degraded in stage 2. `#recycle` retention with the VM clock moved from 80 days back to 92 ahead, so ctimes really age: purged by ctime, never by mtime; a tree moved in by hand waits as a whole until it has been quiet for 30 days; grace period with "would purge" counts, restarted by deleting the epoch; symlinks (also one to a live tree) and nested subvolumes untouched; refused bins (a symlink, reached through one, a mount below); skipped without timesyncd's flag or with a clock behind the last run (the `notBefore` floor is set to 0 here). Pushes that arrive, through the fake Home Assistant: "pool not mounted" (nas-pools-check), a failed btrbk run, a refused cleanup run, a failed cleanup run, and mdadm's DegradedArray from early stage 2; and that mdadm's TestMessage is not pushed. |
| `restic-backup` | The ported UGOS scripts and units on tmpfs "pools" with the production paths: USB repo found and mounted by label, both path groups under host `NAS`, parent snapshots reused, DB dumps, exclusions (`#recycle`, `node_modules`), lock deferral for a running offsite copy or seed, the unverified-days limit, rc=3 as a warning, the weekly offsite copy over sftp (a local sshd on :23) shipping every local snapshot but the irreplaceable set's (by exclusion: a main-set night with 3 of its 4 paths and another host's snapshot go, the irreplaceable group and the seed do not, a retired group is not copied again), the nightly direct upload of the irreplaceable set (one snapshot per tree in order, host `NAS` and its tags, the UGOS one-off's snapshot as parent and its own on the next run, the USB set's excludes, no USB disk needed, an SFTP drop retried, a failing tree pushed and the run incomplete, unreadable files (rc=3) pushed as a warning, an unwritable stamp failing the run, no second upload beside a hand-started one, a second start merging into a running one, a run past TimeoutStartSec pushed as a timeout), the offsite prune waiting for it (unreferenced packs survive the copy and `restic-offsite-prune` until a run completes, or `--force`, which takes no other argument; while a run goes the copy defers forget too, the USB run defers nothing), the copy's own alarms (a forget it cannot lock is deferred, any other forget failure pushed; without the USB disk retention still runs and the skipped copy is pushed; no complete direct run for 8 days, counted from the first start until there is one, pushed), Requisite (a refused start mounts nothing), and the pushes for failed and refused runs, a refusal right after a failure titled as a refusal. |
| `user-services` | jonaa's user units in a lingering user manager: they parse, are enabled exactly where UGOS had them, stay jonaa-only, refuse to start on empty pool mount points, find the tools they shell out to, and the archive-browser healthcheck and atlas-sync watchdog really restart a wedged service. Not the project flakes themselves (`nix develop` needs the network). |
| `docker` | docker 29 starts within seconds on a btrfs data-root written by docker 25 and finds images, a named volume, a created and an `unless-stopped` container; daemon.json, log rotation, `LimitNOFILE`; it refuses to start (and mounts nothing) without the pools or the data-root, the refusal is pushed, and the published ports are open for IPv4 and IPv6. |
| `fans` | Python unit tests, no VM: the UGOS curves, floor, ramping and the safety net (fancurve.py); the daemon against a fake sysfs (fanctl.py): takeover of `pwmN_enable`, the IT8613E's 0-at-255 read-back, fail-safe on any error, sd_notify, and the fail-safe pushes (once per episode, at most one an hour across restarts, never for heat, never blocking). |
| `notify` | notify.nix end to end: `nas-notify` returns at once and its push still arrives after Home Assistant was unreachable for 10 s; the message arrives as sent (`$`, `%`); the token is in no command line, environment or journal. And the real fans.nix daemon in its sandbox (no capabilities, AF_UNIX only, `IPAddressDeny=any`): a VM has no IT8613E, so it pushes "no it87 hwmon device" once, and a restarted daemon keeps the hour. |
| `dryrun` | The kexec dry-run image on a replica: every disk stays byte-identical, md/LVM/btrfs only on RAM COW overlays, NIC naming, watchdog arming, dead-man and thermal-guard reboots. |
| `installer` | The phase-4 cutover (`installer/`, its RUNBOOK) on the same replica, with a UGOS stand-in booted through OVMF and a "surface" VM on its LAN segment. The launcher packs the stand-in's host keys and smbpasswd into the initrd (none left in /dev/shm); surface reaches the installer with StrictHostKeyChecking. Three cycles: 00–04 then the rollback before 05; 00–05 (tree and closure from surface, `--check` with the EFI write test, wrong tokens refused, `--image-verified` from verify-image's `VERIFIED` line) then the rollback with the image streamed from surface; 00–06 and the first boot. Proves: only the md member partitions are ever writable before 05 (EPERM elsewhere, udev change events do not undo the allowlist); 02 backs up the member disks' GPTs and records every superblock copy, 03 checks every copy before (UGOS's flags and 8-byte tail) and after the clear, and the rollback compares them with 02's record; BOOT_TO_FW_UI armed from 03 until 05's rescue entry and around the rollback's dd, clear for every planned reboot; steps run detached through installer-run / installer-wait; pool2 is cleared and checked before pool1; restic samples match; quotas off; the hold (no dead-man or thermal reboot after 03, fans to 255; set again by 02 in the rescue boot); 04's roots, mode-000 Media libraries, Paperless/consume's ACL (reverted by the rollback), normalization with the NAS config's list, `chmod u+rwX` of `~/projects`, every share's nas-smb-guard accepting, the records in root-only directories; 05's fresh-filesystem checks and the rescue entry as the preferred boot entry before nixos-install; 01 refusing a disk 05 started on; the rollback re-flagging the pools before it writes the image, and a second run needing no image; after each rollback the UGACL bit on both pools and an owner/mode/type listing of every entry (and of every POSIX ACL) identical to the provisioned one; after the image rollback the system disk byte-identical and the boot order as before; after all cycles the USB disk byte-identical and every data disk byte-identical outside its md member partition. Then the installed system boots by UEFI from the system NVMe (systemd-boot, the entry bootctl made): health gate, the rescue still preferred, the carried-over host key, sops-nix decrypting with it, pools, the smbpasswd import and every share over SMB (a former mode-000 library too), user units from /etc, `::155`, docker, `nas-cutover-first-boot` PASS (every staged Samba account in passdb, consume's ACL and an SMB write and delete there, its push) and only then the rescue preference dropped; a first boot that dies early lands in the rescue installer; back in NixOS a blessed entry pulls in neither boot-complete.target nor the health gate; `--finalize`. |

## What none of them can prove

The VMs have virtio disks and NICs and no UGREEN hardware, so the dry run (`hosts/nas/dryrun`,
its RUNBOOK) and the cutover (`hosts/nas/installer`, its RUNBOOK) have to show:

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
- **The cutover's firmware side:** EFI variables after UGOS's kexec (the test's stand-in is
  OVMF; 00 reads them and 05 writes a scratch one first), the real firmware honouring the "Linux
  Boot Manager" entry, the boot menu, a reset inside the two windows in which nothing boots (05's
  first minute, the rollback's image restore), and how UGOS would treat pools whose bit was
  cleared (the installer's hold keeps it from finding out).
- **UGREEN quota trees** (objectids 208/209): stock btrfs mounting with them, and `balance`
  (untested anywhere, avoid it).
- **The rest of the real world:** docker 26.1.0 on UGOS's system containerd (the test uses docker
  25), real SMB clients (Windows, macOS), the real Home Assistant delivering a push (the tests use
  a fake), real SMART events (smartd's hook is in no VM test), timesyncd really synchronizing (the
  test touches its flag), the Hetzner Storage Box, the containers themselves, VAAPI on the iGPU,
  systemd-boot and boot counting, the disko layout of the system NVMe, and anything that takes
  hours (scrub on 38 TB, the SMR USB disk).
