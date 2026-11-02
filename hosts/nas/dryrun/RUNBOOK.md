# NAS dry run: runbook

The gate before anything irreversible (vault plan "hosts/nas/NixOS migration.md", phase 3).
UGOS kexecs into a RAM-only NixOS image. The image mounts the pools on a stock kernel after
clearing the UGACL bit **on dm-snapshot overlays only**, images the UGOS system disk, checks
the hardware, and reboots back into UGOS. Every physical disk stays read-only throughout.
Facts: `hosts/nas/README.md`. Image: `default.nix` on top of `kexec-image.nix`, which the cutover
installer (`../installer`, its RUNBOOK) shares. VM test: `test.nix`.

## Guarantees and escape hatches

- Every `sd*`/`nvme*` disk and partition is set read-only by udev the moment it appears.
  The kernel then refuses writes from user space (EPERM). Nothing assembles, activates or
  mounts on its own (no swraid, no LVM autoactivation, no bcache, no gpt-auto, no swap).
- That flag does not stop md: the kernel only *warns* when md/dm write to a read-only device,
  and md rewrites its bitmap superblock on every member at every array start, even
  `--readonly`. The VM test caught this: 1 sector per HDD. So md never sees a raw partition.
  Each member gets a dm-snapshot (`drm-<by-id>`) first, and md's writes land in RAM.
- `btrfstune` only ever runs on `/dev/mapper/pool{1,2}ov`, snapshots of the read-only LVs.
  The USB backup disk is also only mounted through a snapshot (`drm-usb`). All
  copy-on-write files live in one tmpfs capped at their total (17.5 GiB of the 32 GiB).
- Every step checks this again before doing anything. `dryrun-status` shows the
  physical-disk write counters, which must stay at 0.
- **No ad-hoc disk tools.** Do not run `hdparm`, `nvme`, `sg_*`, `smartctl -t`/`-s`,
  `blkdiscard` or `wipefs` by hand. Passthrough ioctls (SG_IO, NVMe admin commands) and
  BLKZEROOUT/BLKDISCARD go around the read-only flag. The procedure only uses read-only
  queries (`smartctl -H -A -i`, `smartctl -n standby`). Not even `e2fsck -n` on a raw
  partition: it fsyncs the device as it closes it, and that cache flush passes the flag too.
  The VM test caught this; 08 runs its checks on dm-snapshots, which take the flush in RAM.
- **Any reboot returns to UGOS.** The firmware boots UGOS from its own NVMe. A reboot
  happens on `systemctl reboot`, the dead-man switches, the thermal guard, a kernel panic
  (30 s), a boot job stuck for 15 min (initrd or stage 2), and the hardware watchdog (IT87,
  10 min). A short press of the power button reboots too, **if** 06 found a "Power Button"
  input (UGOS drives the button through its own `ug_gpio_btn`). Otherwise use a long press
  (hard off), then press once to boot UGOS.
- **The watchdog does not cover the jump.** UGOS's `it87_wdt` stops the timer at the kexec
  itself. The launcher's `KExecWatchdogUSec` only watches UGOS's own shutdown. The image arms
  the watchdog again from its initrd, a few seconds after its kernel starts. From UGOS's last
  shutdown steps until then, nothing resets a hung box.
- Dead-man 1: the box reboots 20 min after boot unless `/run/dryrun-alive` exists.
  Dead-man 2: it reboots 4 h after boot (re-checked every 15 min) unless `/run/dryrun-extend`
  was touched less than 2 h ago. Each touch is logged; touch it again to renew. Change the
  times at launch with `--alive 30min` / `--cap 6h`.
- Thermal guard: reboots if any HDD is ≥ 50 °C, the NVMe is ≥ 80 °C or the CPU is ≥ 95 °C
  in 2 samples in a row (30 s apart). It also reboots if a sensor it has seen goes missing for
  10 samples (5 min); a `wall` message goes out as soon as one is missing. It watches the
  bay HDDs and both NVMes by by-id name; other disks (the USB backup disk, 00's scsi_debug
  test disk) neither count nor go missing. UGOS's fan driver is gone after the kexec. The EC
  most likely keeps the last fan duty.
- sshd answers on IPv4 from 192.168.178.0/24 only. It does not listen on IPv6, because the
  `::155` token can re-open UGOS's Fritz!Box IPv6 pinhole.

## Someone at the box

**Someone must be within reach of the NAS's power button for the whole dry run.** These
cases need a human:

- **A hang between UGOS's kexec and the image's initrd** (UGOS's last shutdown steps, the
  kernel handover, early boot). The watchdog is not armed there. Hold the power button
  until the box is off, then press it once: UGOS boots as before, because nothing was
  written.
- **Anything that powers the box off.** A short press of the button reboots into UGOS if 06
  found a "Power Button" input; otherwise use a long press (hard off) and press again to
  boot UGOS. A thermal critical trip, a long press or an AC loss leaves the box off. UGOS's
  `/proc/it86/startup` is "power off", so it stays off after AC returns. Press the button.
- **An operator who vanished while `/run/dryrun-extend` is fresh.** The image then holds the
  box for up to 2 h after the last touch. Whoever is at the box can return to UGOS sooner: a
  short press if 06 found a "Power Button" input, otherwise a long press and a press again.

## Expected downtime

About 1.5 to 3 h without step 07, plus up to 2 h if you start the optional pool1 check.
UGOS shutdown and the kexec take ~5 min. Steps 00–03 take ~5 min, 04 ~10–20 min (the
pool2 check) and 05 ~10–30 min (restic reads the slow SMR USB disk). Step 08 takes 10–60 min,
depending on the receiving host's link, plus ~5 min for its second read and the read-only
fsck of the source. Step 06 takes ~5 min and step 09 ~5 min. Back in UGOS allow ~10 min
until the containers are healthy. Users notice that every service is down.

## 1. Before the day

1. Pick a window outside 03:00–05:30 (restic). The launcher refuses inside it, while
   `restic-backup`/`restic-offsite` run, while a btrfs balance or scrub runs, and unless md1
   is `[4/4] [UUUU]` and md2 `[1/1] [U]` with `sync_action` idle. The scrub starts on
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
3. The receiving host for step 08 is surface, in pull mode (it does not accept inbound
   ssh). It needs 25–60 GB free (UGOS's `/overlay` holds ~83 GB; how well it compresses is
   unknown) and Jona's age identity (`~/.config/sops/age/keys.txt`) to verify the image.
4. Make sure the Fritz!Box keeps 192.168.178.161 for the NAS. The image uses it statically.

## 2. Launch (on UGOS)

Root on UGOS only exists through docker. Do a check run first. It changes nothing: it runs
every check, reads `KExecWatchdogUSec` over the same bus the real launch writes it on, and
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
**Abort before typing `kexec`:** answer anything else. UGOS keeps running, the kexec image
is unloaded and `KExecWatchdogUSec` goes back to its old value.

## 3. Connect

After 3–5 min: UGOS first stops its ~45 containers, then the image boots in about a minute.
The host keys are new on every boot, so nobody can verify them: never forward your agent
(`-A`) into this session.

```sh
ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@192.168.178.161
touch /run/dryrun-alive        # do this first: otherwise the box reboots 20 min after boot
dryrun-status
```

**No ssh after ~5 min:** wait. The alive dead-man reboots into UGOS at 20 min, and the
watchdog does it earlier if the image hangs after its initrd. If UGOS is not back after
~30 min, power-cycle the box (see "Someone at the box").

## 4. Procedure

Each step logs to `/run/dryrun/<step>.log`, ends with `RESULT: <step> PASS|FAIL`, can be
re-run, and refuses to start if its predecessor did not pass. **At any FAIL: stop, read the
log, decide.** `dryrun-09-teardown` followed by `systemctl reboot` is always a safe exit.
A bare `systemctl reboot` is safe too: the disks are read-only whatever state you are in.

| step | what to expect | if it fails |
|---|---|---|
| `dryrun-00-preflight` | every disk/partition RO, scsi_debug write self-test EPERM, write counters 0, no md/dm, LVM config, all by-ids present, thermal guard reading all 4 HDDs, IT87 watchdog pinged | anything RO-related: `systemctl reboot` now. A missing disk or sensor: reboot, investigate under UGOS |
| `dryrun-01-assemble-ro` | per member, md's metadata first: the raw bytes up to the data offset (superblock, bitmap; O_DIRECT), `--examine`, `--examine-bitmap`. Then md1 (RAID5, 4 members) and md2 by UUID, `readonly`, each assembled from per-member dm-snapshots. The log shows the few sectors md wrote into them. No LV appears on its own. Exactly the two LVs active read-only. Write counters still 0 | do not retry with other options. Run 09 + reboot |
| `dryrun-02-expect-mount-failure` | both LVs `0x4000000000000361`. Mounting pool2 fails with "unknown incompat features (0x4000000000000000)" | if pool2 *mounts*, the diagnosis is wrong: stop, run 09, reboot, rethink |
| `dryrun-03-overlay` | `pool1ov`/`pool2ov` exist (8 GiB sparse COW each in the 17.5 GiB tmpfs). Origin hashes recorded | 09 + reboot |
| `dryrun-04-clear-on-overlay [--check-pool1]` | `ugreen-btrfstune --ugacl 0` on pool2ov, then pool1ov, flags `0x361`, the origins still read `0x4000000000000361`. Stock `btrfs check --readonly` of pool2ov in unit `dryrun-check-pool2` (MemoryMax 8 GiB, 1 h), clean. Qgroup-only differences are a WARN: UGOS left pool2's qgroups inconsistent | errors outside the qgroup section are the finding of the day: save `/run/dryrun/04-check-pool2.log` (scp it off), then 09 + reboot. "stopped by its cap": `--recheck --memmax 12G` |
| `--check-pool1` (optional) | a lowmem check of pool1 (46 GiB metadata, 167 subvolumes) runs in the background as `dryrun-check-pool1`, capped at 2 h and 6 GiB. It is unlikely to finish and is informational only. 05 waits for it; `systemctl stop dryrun-check-pool1` ends it | |
| `dryrun-05-mount-verify` | both overlays mount ro on the stock kernel, no corruption in the kernel log (qgroup/temp-fsid notes are WARN; `state E` on the `rescue=nologreplay` mounts is btrfs's no-transactions mode, not damage), 167/3 subvolumes (a different count is a WARN; snapshots rotate), share roots and their xattrs recorded (predicted `d---------`), 30 unchanged files byte-identical with the latest restic snapshot on the USB disk, the share-root fix (`chown 1000:10`, `chmod 0770`) lets jonaa in and keeps ingo out | corruption lines or a content mismatch: stop, keep the logs, 09 + reboot. A share-root mode other than predicted is a finding for samba.nix, not a failure |
| `dryrun-05b-qgroups` | quotas are on and inconsistent on both pools. On the rw COW overlays (pool2, then pool1 if its COW is < 50 % used) it records `btrfs qgroup show`, times `btrfs quota disable`, and records the kernel log and COW growth. That is the cutover's step, rehearsed. A pool whose qgroup status says RESCAN is skipped, because a rw mount alone would resume the rescan. Never run `quota rescan` | a FAIL here is information for the cutover, not a reason to abort |
| `dryrun-05c-ownership` | starts the background inventory (unit `dryrun-inventory`, read-only). Per tree (`@home`, Paperless, Projects, Resources, Games, Unsorted, docker, Archive, then Media), one after the other, 30 min each, 2 h in total, it finds everything owned by uid 0 or not `u+rw` and writes `/run/dryrun/05c/<tree>.txt.zst`. It also records the real `stat` of the share roots (as 05 saw them before its rw test), both homes, `~/projects`, `~/.config`, `~/.config/systemd/user`, `~/documents`, `~/.ssh`, `Paperless/consume`, every `#recycle`, plus `getfattr` of both homes. Run it again for progress; once done it prints counts per (uid:gid, mode) and per first-level directory (`05c-summary.txt`). No `-xdev`: every btrfs subvolume has its own st_dev, and `-xdev` would skip `@home/jonaa` and `@home/ingo`. 07 refuses to start and 09 stops it while it runs | a timed-out tree is marked `timeout` (incomplete list). Re-run with `--restart` to redo everything |
| `dryrun-08-image-system-disk stream` | **before 06.** The UGOS system NVMe (119 GiB, ~85 GB used) through `zstd -T0 -3` and `age` (Jona's key), ~25–60 GB, pulled from surface. The NAS hashes the raw, zst and age streams, reads the source a second time (must hash the same), and checks its GPT (`sgdisk -v`) and every ext4/vfat partition read-only (`e2fsck -fn`, `fsck.vfat -n`, each on a dm-snapshot of the partition) | see "Step 08" below; no phase 4 without it |
| `dryrun-06-hw-checks` | `lan0` (the cabled AQC113, by MAC; `lan1` stays unconfigured) link and speed, the `::155` address, VAAPI via iHD, SMART, sensors, UPS on USB, watchdog, whether NixOS sees a "Power Button" input (decides short vs. long press, above), I2C adapter list (no address probed). Last, it checks that `modinfo -n it87` is the frankcrawford build in `updates/` (not the in-tree `it87.ko.xz`), loads it (plain, then `ignore_resource_conflict=1`) and records fan/pwm values without writing them. It loads it87 only once 08 has passed, since that load can reset the box | an unexpected reset right after the it87 log line means the ACPI race happened; UGOS comes back by itself |
| 06b (optional, by hand) | the PWM write test below, only after 06 and only with the thermal guard running | |
| `dryrun-07-docker-netns` (optional) | dockerd ≥ 29 on `/volume2/@docker` in a network namespace with only loopback. It refuses privileged containers, CapAdd SYS_ADMIN/SYS_RAWIO/ALL (SYS_MODULE only for tailscale), devices other than `/dev/dri` and `/dev/net/tun`, and binds of `/`, `/dev`, `/sys`, `/proc`; `--skip-refused` keeps those stopped instead. The watch unit `dryrun-docker-watch` stops dockerd at 70 % COW or < 2 GiB RAM for as long as it runs, `--keep-running` included. Watch whether the 26.1 data-root is accepted and which containers start | VPN, tailscale, ddns, DNS: expected to fail (no network). Anything else is a finding |
| `dryrun-09-teardown` | stops dockerd, its watch and the checks, unmounts, removes the pool overlays, origin regions and PV areas unchanged, LVs off, md stopped, member overlays removed, no dm device left, then every member's md metadata re-read (O_DIRECT, page cache dropped) and byte-identical to before 01, write counters still 0 (printed even if 09 stops early) | a CHANGED line must never happen: keep the session, copy `/run/dryrun/*` off, tell Jona before rebooting |

Order with the background jobs: 05 → 05b → 05c (starts the inventory) → 08 while the
inventory runs → 06 (→ 06b) → 05c again for the summary → 07 (optional) → 09.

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

The image holds UGOS's secrets: its SSH host keys, `smbpasswd`, the nasdb RSA key and its
OTP secret. So 08 encrypts it on the NAS with `age` to Jona's key, and only his identity
can read it. Pull it from surface, in a terminal that does not forward your agent:

```sh
d=ugos-system-nvme-YSO128GTLCW-E3C-2_511250701135012045-$(date +%Y%m%d)
nas='ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@192.168.178.161'
(umask 077; $nas dryrun-08-image-system-disk stream > $d.img.zst.age)
$nas cat /run/dryrun/08-system-disk.sha256 > $d.sha256     # raw, zst, age, re-read: computed on the NAS
```

The log of 08 (on your terminal and in `/run/dryrun/08-image-system-disk.log`) must show
the second read equal to the raw stream, `sgdisk -v` clean, and `e2fsck -fn` /
`fsck.vfat -n` clean for every ext4/vfat partition of the source. The image is
byte-identical to that source, so these are the image's results too.

`--plain` writes a plain `.img.zst` instead. Keep that one at mode 0600: whoever reads it has
UGOS's keys. Push mode (`dryrun-08-image-system-disk push user@host dir`) needs `ssh -A`
into a box whose host key nobody verified. Use it only if pulling is impossible.

**Phase 4 gate: nobody proceeds to phase 4 before this passes on the stored image.** There
is no public UGOS recovery image (support hands one out on request only), so this image is
the only practical rollback. The cutover takes a fresh one with the same pipeline (installer
step 01, `../installer/RUNBOOK.md`) and checks it the same way:

```sh
hosts/nas/dryrun/verify-image.sh --hashes $d.sha256 $d.img.zst.age    # on surface, as jonaa
```

It needs no root (it uses `nix shell` for its tools) and never writes plaintext to disk:

1. The stored file must hash like the age stream the NAS sent.
2. One streamed `age -d | zstd -dc` pass decodes every zstd frame against its checksum. The
   zst and raw streams must hash like the NAS's zst, raw and re-read hashes.
3. `sgdisk -v` runs on a sparse skeleton holding only the two GPT copies.
4. Each partition is extracted (sparse) into a private directory in `/dev/shm`, checked with
   `e2fsck -fn` or `fsck.vfat -n`, and deleted again.

The trade-off: plaintext only exists in RAM, so a partition larger than the free tmpfs is
not checked on surface. On UGOS that is the 109 GiB `/overlay` (p7), and 08 checked it on the
NAS. `--workdir DIR` checks it on surface too, but then its plaintext sits on that disk until
the check ends. The script ends with `RESULT: PASS` or `RESULT: FAIL`; a pass also prints
`VERIFIED raw sha256 <hash>`, the hash the cutover's step 05 takes as `--image-verified`.

Rollback after phase 4: `installer-rollback-to-ugos --restore-system-disk` writes the
decrypted image back to the system NVMe (O_DIRECT) and checks it against `raw` in `$d.sha256`,
while writing and in a second read (`../installer/RUNBOOK.md`, "Rollback").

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
has subvolumes, share roots `root:root 000`, a restic repo on the "USB" disk, a UGOS-like
system disk (ESP, ext4, swap, ext4) and the UGACL bit set by `ugreen-btrfstune --ugacl 1`.
A UGOS stand-in VM runs the real launcher. The launcher must refuse while the arrays are not
assembled and while md1 runs a check, and pass once both are idle; then it kexecs into the
image. Steps 00–05, 05b, 05c, 07, 08 and 09 run (07 on an empty data-root, plus its audit
against a set of risky container configs). 08's age image passes `verify-image.sh`. The
image reboots. The raw sha256 of every disk image, taken on the host right after the kexec,
is identical after the procedure and after every later boot. That is the core proof.

The test also covers:

- a refused write, and the absence of md/LVM auto-activation;
- the watchdog armed by the initrd's PID 1 before switch-root, the job timeouts, sshd on
  IPv4 only, and the power key set to reboot;
- the two NICs enumerating `:41` first, like the board's. `lan0` must still be `:40`, with
  the static address and the `::155` token address from SLAAC (no privacy address), and
  `lan1` must stay unmanaged;
- both dead-man switches: a stale extend file must not hold the cap;
- the thermal guard rebooting on heat and on a lost sensor.

It cannot prove:

- the IT87 watchdog, fans, LEDs, iGPU, NIC or UPS on the real board (step 06 does that);
- UGOS's own kexec, `KExecWatchdogUSec` and `stop_on_reboot` behaviour;
- the UGREEN quota tree and the real ACL xattrs (unknown to a stock kernel and `btrfs check`);
- 38 TB-scale timing and memory;
- docker on the real data-root (step 07).

Those are exactly what the dry run on the hardware is for.
