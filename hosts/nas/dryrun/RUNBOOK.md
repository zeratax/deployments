# NAS dry run: runbook

The gate before anything irreversible (vault plan "hosts/nas/NixOS migration.md", phase 3).
UGOS kexecs into a RAM-only NixOS image. The image mounts the pools on a stock kernel after
clearing the UGACL bit **on dm-snapshot overlays only**, checks the hardware, images the UGOS
system disk, and reboots back into UGOS. Every physical disk stays read-only throughout.
Facts: `hosts/nas/README.md`. Image: `default.nix`. VM test: `test.nix`.

## Guarantees and escape hatches

- Every `sd*`/`nvme*` disk and partition is set read-only by udev the moment it appears.
  The kernel then refuses writes from user space (EPERM). Nothing assembles, activates or
  mounts on its own.
- That flag does not stop md: the kernel only *warns* when md/dm write to a read-only device,
  and md rewrites its bitmap superblock on every member at every array start, even
  `--readonly`. The VM test caught this: 1 sector per HDD. So md never sees a raw partition.
  Each member gets a dm-snapshot (`drm-<by-id>`) first, and md's writes land in RAM.
- `btrfstune` only ever runs on `/dev/mapper/pool{1,2}ov`, snapshots of the read-only LVs.
  The USB backup disk is also only mounted through a snapshot (`drm-usb`). All
  copy-on-write files live in one size-capped tmpfs.
- Every step checks this again before doing anything. `dryrun-status` shows the
  physical-disk write counters, which must stay at 0.
- **Any reboot returns to UGOS.** The firmware boots UGOS from its own NVMe. A reboot
  happens on `systemctl reboot`, the dead-man switches, the thermal guard, a kernel panic
  (30 s), and the hardware watchdog (IT87, 10 min).
- Dead-man 1: the box reboots 20 min after boot unless `/run/dryrun-alive` exists.
  Dead-man 2: it reboots 4 h after boot unless `/run/dryrun-extend` exists (re-checked every
  15 min). Change these at launch with `--alive 30min` / `--cap 6h`.
- Thermal guard: reboots if any HDD is ≥ 50 °C, the NVMe is ≥ 80 °C or the CPU is ≥ 95 °C
  in 2 samples in a row (30 s apart). UGOS's fan driver is gone after the kexec. The EC most
  likely keeps the last fan duty.
- If the image never comes up, the watchdog (armed for 10 min across the kexec) resets the
  box into UGOS. If even that fails, press and hold the power button, then power on. UGOS
  boots exactly as before, because nothing was written.

## Expected downtime

About 1.5 to 3 h without step 07, plus up to 2 h if you start the optional pool1 check.
UGOS shutdown and the kexec take ~5 min. Steps 00–03 take ~5 min, 04 ~10–20 min (the
pool2 check), 05 ~10–30 min (restic reads the slow SMR USB disk) and 06 ~5 min. Step 08
takes 10–60 min, depending on the receiving host's link. Step 09 takes ~5 min. Back in UGOS
allow ~10 min until the containers are healthy. Users notice that every service is down.

## 1. Before the day

1. Pick a window outside 03:00–05:30 (restic). The launcher refuses inside it, while
   `restic-backup`/`restic-offsite` run, and while a btrfs scrub runs. The scrub starts on
   the 1st of each month at 04:00 and takes ~41 h on pool1. Stop it with
   `btrfs scrub cancel /volume1` and continue it later with `btrfs scrub resume /volume1`.
2. Build the tree on surface (or kaine) and copy it. rsync into the NAS does not work, so
   use tar. `-h` dereferences the store symlinks, and `--mode=u+w` keeps the copy
   replaceable:

   ```sh
   cd ~/Projects/deployments && nix build path:.#nas-dryrun-kexec
   tar -chf - --mode=u+w -C result . | ssh -F /dev/null jonaa@192.168.178.161 \
     'mkdir -p /volume2/tmp/nixos-migration/dryrun && tar -C /volume2/tmp/nixos-migration/dryrun -xf -'
   ssh -F /dev/null jonaa@192.168.178.161 'cd /volume2/tmp/nixos-migration/dryrun && sha256sum -c SHA256SUMS'
   ```

   `/volume2/tmp` ages files out after 10 days, so copy shortly before the run.
3. Pick the receiving host for step 08. It needs ~35 GB free and `zstd`. kaine works in
   push mode. surface works in pull mode, because it does not accept inbound ssh.

## 2. Launch (on UGOS)

Root on UGOS only exists through docker. Do a check run first: it changes nothing and
loads and unloads the image once:

```sh
ssh -F /dev/null jonaa@192.168.178.161
docker run --rm -it --privileged --pid=host -v /:/host debian:12 \
  chroot /host /volume2/tmp/nixos-migration/dryrun/launch-from-ugos.sh --check
docker run --rm -it --privileged --pid=host -v /:/host debian:12 \
  chroot /host /volume2/tmp/nixos-migration/dryrun/launch-from-ugos.sh
```

The launcher prints the plan and records UGOS's state as `pre-kexec-*.txt` next to itself.
It asks you to type `kexec`; agents pass `--yes`, and only after Jona approved the downtime.
UGOS then shuts down cleanly via `systemctl kexec`, and the ssh session drops.
**Abort before typing `kexec`:** answer anything else. UGOS keeps running and the kexec
image is unloaded.

## 3. Connect

After 3–5 min: UGOS first stops its ~45 containers, then the image boots in about a minute.
The host keys are new on every boot:

```sh
ssh -A -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@192.168.178.161
touch /run/dryrun-alive        # do this first: otherwise the box reboots 20 min after boot
dryrun-status
```

`-A` is only needed for step 08 in push mode, since the image holds no private keys.
**No ssh after ~5 min:** do nothing. The alive dead-man reboots into UGOS at 20 min, and
the watchdog does it earlier if the image hangs.

## 4. Procedure

Each step logs to `/run/dryrun/<step>.log`, ends with `RESULT: <step> PASS|FAIL`, can be
re-run, and refuses to start if its predecessor did not pass. **At any FAIL: stop, read the
log, decide.** `dryrun-09-teardown` followed by `systemctl reboot` is always a safe exit.
A bare `systemctl reboot` is safe too: the disks are read-only whatever state you are in.

| step | what to expect | if it fails |
|---|---|---|
| `dryrun-00-preflight` | every disk/partition RO, scsi_debug write self-test EPERM, write counters 0, no md/dm, LVM config, all by-ids present, thermal guard reading all 4 HDDs, IT87 watchdog pinged | anything RO-related: `systemctl reboot` now. A missing disk or sensor: reboot, investigate under UGOS |
| `dryrun-01-assemble-ro` | md1 (RAID5, 4 members) and md2 by UUID, `readonly`, each assembled from per-member dm-snapshots. The log shows the few sectors md wrote into them. No LV appears on its own. Exactly the two LVs active read-only. Write counters still 0 | do not retry with other options. Run 09 + reboot |
| `dryrun-02-expect-mount-failure` | both LVs `0x4000000000000361`. Mounting pool2 fails with "unknown incompat features (0x4000000000000000)" | if pool2 *mounts*, the diagnosis is wrong: stop, run 09, reboot, rethink |
| `dryrun-03-overlay` | `pool1ov`/`pool2ov` exist (8 GiB sparse COW each in a 17 GiB tmpfs). Origin hashes recorded | 09 + reboot |
| `dryrun-04-clear-on-overlay [--check-pool1]` | `ugreen-btrfstune --ugacl 0` on pool2ov, then pool1ov, flags `0x361`, the origins still read `0x4000000000000361`. Stock `btrfs check --readonly` of pool2ov clean (qgroup-only differences are a WARN: UGOS left pool2's qgroups inconsistent) | errors outside the qgroup section are the finding of the day: save `/run/dryrun/04-check-pool2.log` (scp it off), then 09 + reboot |
| `--check-pool1` (optional) | a lowmem check of pool1 (46 GiB metadata, 167 subvolumes) runs in the background, capped at 2 h. It is unlikely to finish and is informational only. 05 waits for it; `systemctl stop dryrun-check-pool1` ends it | |
| `dryrun-05-mount-verify` | both overlays mount ro on the stock kernel, no corruption in dmesg (qgroup/temp-fsid notes are WARN; `state E` on the `rescue=nologreplay` mounts is btrfs's no-transactions mode, not damage), 167/3 subvolumes (a different count is a WARN; snapshots rotate), share roots and their xattrs recorded (predicted `d---------`), 30 unchanged files byte-identical with the latest restic snapshot on the USB disk, the share-root fix (`chown 1000:10`, `chmod 0770`) lets jonaa in and keeps ingo out | corruption lines or a content mismatch: stop, keep the logs, 09 + reboot. A share-root mode other than predicted is a finding for samba.nix, not a failure |
| `dryrun-05b-qgroups` | quotas are on and inconsistent on both pools. On the rw COW overlays (pool2, then pool1 if its COW is < 50 % used) it records `btrfs qgroup show`, times `btrfs quota disable`, and records the kernel log and COW growth. That is the cutover's step, rehearsed. A pool whose qgroup status says RESCAN is skipped, because a rw mount alone would resume the rescan. Never run `quota rescan` | a FAIL here is information for the cutover, not a reason to abort |
| `dryrun-05c-ownership` | starts the background inventory (unit `dryrun-inventory`, read-only). Per tree (`@home`, Paperless, Projects, Resources, Games, Unsorted, docker, Archive, then Media), one after the other, 30 min each, 2 h in total, it finds everything owned by uid 0 or not `u+rw` and writes `/run/dryrun/05c/<tree>.txt.zst`. It also records the real `stat` of the share roots (as 05 saw them before its rw test), both homes, `~/projects`, `~/.config`, `~/.config/systemd/user`, `~/documents`, `~/.ssh`, `Paperless/consume`, every `#recycle`, plus `getfattr` of both homes. Run it again for progress; once done it prints counts per (uid:gid, mode) and per first-level directory (`05c-summary.txt`). No `-xdev`: every btrfs subvolume has its own st_dev, and `-xdev` would skip `@home/jonaa` and `@home/ingo`. 07 refuses to start and 09 stops it while it runs | a timed-out tree is marked `timeout` (incomplete list). Re-run with `--restart` to redo everything |
| `dryrun-06-hw-checks` | `lan0` (the cabled AQC113, by MAC; `lan1` stays unconfigured) link and speed, VAAPI via iHD, SMART, sensors, UPS on USB, watchdog, I2C adapter list (no address probed). Last, it checks that `modinfo -n it87` is the frankcrawford build in `updates/` (not the in-tree `it87.ko.xz`), loads it (plain, then `ignore_resource_conflict=1`), and records fan/pwm values without writing them | an unexpected reset right after the it87 log line means the ACPI race happened; UGOS comes back by itself |
| 06b (optional, by hand) | the PWM write test below, only after 06 and only with the thermal guard running | |
| `dryrun-08-image-system-disk` | the UGOS system NVMe (119 GiB, ~78 GB used) streamed through `zstd -T0 -3`, ~25–35 GB, with raw and compressed sha256 | see below |
| `dryrun-07-docker-netns` (optional) | dockerd ≥ 29 on `/volume2/@docker` in a network namespace with only loopback. Watch whether the 26.1 data-root is accepted and which containers start. Stops itself at 70 % COW or < 2 GiB RAM | VPN, tailscale, ddns, DNS: expected to fail (no network). Anything else is a finding |
| `dryrun-09-teardown` | unmounts, removes the pool overlays, origin regions and PV areas unchanged, LVs off, md stopped, member overlays removed, no dm device left, every member's md superblock byte-identical to before 01, write counters still 0 | a CHANGED line must never happen: keep the session, copy `/run/dryrun/*` off, tell Jona before rebooting |

Run 08 right after 05 if time is short. It only reads, and its image is the UGOS rollback.
Order with the background jobs: 05 → 05b → 05c (starts the inventory) → 06 → 08 while the
inventory runs → 05c again for the summary → 07 (optional) → 09.

### 06b (optional, by hand): do the fans follow PWM?

The real config's `nas-fans` daemon will drive pwm2 (CPU) and pwm3/pwm4 (drive bays) with
UGOS's curves and a 255 fail-safe. This checks the hardware half of that by hand, after the
read-only readout of 06 (`/run/dryrun/06-hw/fans.txt` holds the values to restore). Keep
`systemctl is-active dryrun-thermal-guard` = active the whole time.

```sh
h=$(echo /sys/devices/platform/it87.*/hwmon/hwmon*)
grep -H . $h/pwm[234] $h/pwm[234]_enable $h/fan[234]_input   # same as fans.txt?
for n in 2 3 4; do
  e=$(cat $h/pwm${n}_enable) p=$(cat $h/pwm$n)               # recorded values
  echo 1 > $h/pwm${n}_enable; echo 150 > $h/pwm$n            # manual, mid duty
  sleep 15; echo "pwm$n=150 -> fan$n $(cat $h/fan${n}_input) rpm"
  echo $p > $h/pwm$n; echo $e > $h/pwm${n}_enable            # restore duty first, then mode
  sleep 15; echo "restored pwm$n=$p enable=$e -> fan$n $(cat $h/fan${n}_input) rpm"
done
```

The RPMs should drop or rise with the duty and return afterwards. If a fan stops or does
not come back, write `255` to its `pwmN` (full speed) and reboot into UGOS.

### Step 08: imaging the UGOS system disk

Push mode, from the image, to a host that accepts ssh (with your agent forwarded via `ssh -A`):

```sh
dryrun-08-image-system-disk push jonaa@192.168.178.67 /home/jonaa/ugos-backup
```

Pull mode, run on the receiving host (e.g. surface):

```sh
ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@192.168.178.161 \
  dryrun-08-image-system-disk stream > ugos-system-nvme-YSO128GTLCW-E3C-2_511250701135012045-$(date +%Y%m%d).img.zst
ssh ... root@192.168.178.161 cat /run/dryrun/08-system-disk.raw.sha256  # raw-stream hash, computed on the NAS
ssh ... root@192.168.178.161 cat /run/dryrun/08-system-disk.zst.sha256  # compressed-stream hash
```

**Phase 4 gate: nobody proceeds to phase 4 before both of these pass on the stored image.**
There is no public UGOS recovery image (support hands one out on request only), so this
image is the only practical rollback:

```sh
zstd -t ugos-system-*.img.zst                                   # integrity of the zstd frames
sha256sum ugos-system-*.img.zst                                 # == the .zst.sha256 from the NAS
zstd -dc ugos-system-*.img.zst | sha256sum                      # == the raw .sha256 from the NAS
```

## 5. Return to UGOS

`/run/dryrun` lives in RAM: copy it off **before** the reboot (09 prints this too):

```sh
# on surface
ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@192.168.178.161 \
  'tar -C /run -czf - --exclude=dryrun/mnt --exclude=dryrun/cow --exclude=dryrun/docker dryrun' \
  > nas-dryrun-logs-$(date +%F).tgz
```

Then, on the NAS:

```sh
systemctl reboot
```

Wait ~5 min for UGOS, then check it read-only (root, so via docker again):

```sh
docker run --rm -it --privileged --pid=host -v /:/host debian:12 \
  chroot /host /volume2/tmp/nixos-migration/dryrun/ugos-post-check.sh
```

It checks that `/volume1`, `/volume2` and `/home` are mounted with `ugacl` and that both
pools still read `incompat_flags 0x4000000000000361`. It also checks that md1 is `[4/4]
[UUUU]` and md2 `[1/1] [U]` with no resync, that the restic and scrub timers are active,
and that every container that was up before the kexec is up again with none unhealthy.
Healthchecks need a few minutes, so re-run if it says "starting".

## What the VM test proves, and what it can't

`test.nix` builds a miniature replica: md1 RAID5 over 4 disks and md2 as a single-leg
RAID1, with the production UUIDs, names, VG/LV names, labels, fs UUIDs and disk by-ids. It
has subvolumes, share roots `root:root 000`, a restic repo on the "USB" disk and the UGACL
bit set by `ugreen-btrfstune --ugacl 1`. A UGOS stand-in VM runs the real launcher, which
kexecs into the image. Then steps 00–05, 05b, 05c, 08 and 09 run, and the image reboots.
The raw sha256 of every disk image, taken on the host, is identical afterwards. That is the
core proof. The test also covers a refused write, the absence of md/LVM auto-activation, and
both dead-man switches and the thermal guard rebooting. Its two NICs enumerate `:41` first,
like the board's: `lan0` must still be `:40`, with the static address and the `::155` token
address from SLAAC (no privacy address), and `lan1` must stay unmanaged.

It cannot prove: the IT87 watchdog, fans, LEDs, iGPU, NIC or UPS on the real board (step 06
does that), the UGREEN quota tree and the real ACL xattrs (unknown to a stock kernel and
`btrfs check`), 38 TB-scale timing and memory, or docker on the real data-root (step 07).
Those are exactly what the dry run on the hardware is for.
