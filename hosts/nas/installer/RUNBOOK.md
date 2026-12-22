# NAS cutover: runbook (phase 4, UGOS → NixOS)

The irreversible step of the migration (vault plan "hosts/nas/NixOS migration.md", phase 4),
built like the dry run (`../dryrun/RUNBOOK.md`): UGOS kexecs into a RAM-only installer, and
a numbered procedure assembles the arrays read-write, clears the UGACL bit on the real pools,
prepares them with the NAS config's own lists and scripts, installs `nixosConfigurations.nas`
on the system NVMe and reboots into it. Every step logs to `/run/installer/<step>.log`, ends
with `RESULT: <step> PASS|FAIL`, can be re-run, and refuses to start unless its predecessor
passed (`DR_FORCE=1` overrides, on your own head). Facts: `../README.md`. Image: `default.nix`.
VM test: `test.nix`. Ownership decisions: `../OWNERSHIP.md`.

## Guarantees and escape hatches

Everything of the dry run's image holds (`../dryrun/kexec-image.nix`): every `sd*`/`nvme*`
disk and partition is set read-only by udev the moment it appears, nothing assembles,
activates or mounts on its own, the IT87 watchdog is armed again from the initrd, a stuck
boot job, a panic, the dead-man switches and the thermal guard reboot, sshd answers on IPv4
from the LAN only. What the installer adds:

- **A write allowlist** (`/run/installer/rw-allow`, `installer-status` shows it). A device
  becomes writable only when a step puts it there, with the step and the reason, and only two
  kinds can ever be on it: the five md member partitions (02) and the system NVMe, by its
  by-id (05, the rollback). An entry is pinned to the disk's diskseq: a disk that
  re-enumerates is a new device and read-only again. The udev rule leaves listed devices
  writable and sets everything else read-only again on every event. The USB backup disk and
  any stray disk stay read-only throughout. **But from 02 until the rollback revokes it, the
  WHOLE disk of each md member accepts writes** (md needs the disk writable to write its
  partition): its GPT and the HDDs' `UGREEN-PRO` p1 included. Only nothing addresses them, and
  the accounting at the end of each step (writes per partition; one outside an allowlisted
  partition is a FAIL) only notices after the fact. 02 backs up each member disk's GPT first
  (`sgdisk --backup`, put back with `sgdisk --load-backup`).
- **The hold** (`/run/installer/hold.d/pools-modified`). Whenever a reboot would not boot
  UGOS on pools as UGOS left them, the dead-man switches and the thermal guard log and warn
  but no longer reboot; on heat the guard drives every it87 fan channel to full speed instead.
  That needs it87 loaded with a writable pwm channel: 00 FAILs without one (it loads it87 itself
  only on a pristine, unheld image, as the dry run's 06 did) and 03 refuses to start. Held: from
  the first `btrfstune` in 03 on, from the start of 05, in a fresh boot as soon as 02 finds a
  pool without the bit or disko's partitions on the system disk (carrying on after an unplanned
  reboot, the rescue installer), and for the whole rollback, which clears it once the pools
  carry the bit again.
- **No unattended boot in the bad windows.** From the first `btrfstune` until 05's rescue
  entry is the preferred boot entry, and while the rollback writes the image back, the
  firmware's `BOOT_TO_FW_UI` is armed (OsIndications): a panic, watchdog reset or mains loss
  stops in the firmware setup instead of booting UGOS on cleared pools or a half-written disk.
  Every planned reboot path clears it first (06, the end of the rollback); `installer-status`
  shows it. If the firmware does not offer it (00 says so), such a reset boots on.
- **UGOS's superblocks, all copies.** `ugreen-btrfstune --ugacl 0` also zeroes the last 8
  bytes of each 4 KiB superblock copy (UGREEN's `s_ugacl_magic`, `s_archive_version`); `--ugacl
  1` writes the constants back, and on the real pools all three copies hold exactly those
  (README). 02 records flags and tail of every copy, 03 refuses unless they are UGOS's and
  checks every copy after the clear, the rollback compares every copy with 02's first record
  after `--ugacl 1` (a mismatch is a FAIL, the hold stays).
- **Records that last.** Everything the rollback needs lives in root-only directories at the
  top of the pools, never in `/volume2/tmp` (jonaa's, aged out after 10 days on UGOS and on
  NixOS): `/volume2/nixos-migration` holds the ownership and mode records, the cutover state
  (`cutover/`) and the installer tree 05 keeps (`installer/`); `/volume1/nixos-migration`
  holds the docker-metadata tar. A record is written, synced and renamed into place before the
  change it records; a re-run applies an existing record again instead of taking a new one.
- **UGOS's identity.** The launcher packs UGOS's SSH host keys and `/etc/samba/smbpasswd`
  into a cpio in a fresh tmpfs directory (`/dev/shm`, 0700, files 0600), puts it in front of
  the initrd for `kexec -l` and deletes it right after the load. Never through the nix store.
  The image moves the files to `/run/installer/secrets` in its initrd, and sshd uses the keys:
  **known_hosts stays valid, no `StrictHostKeyChecking=no` this time.** A host key warning
  means the keys did not make it: stop. The launcher refuses keys other than the NAS's
  (`hostkeys.expected`); 00 checks that the ed25519 key derives the `.sops.yaml` recipient and
  decrypts a secret of `secrets/nas.yaml` with it.
- **The target's own logic.** The disko script, the toplevel 05 may install, the ownership
  normalization (script and list), the tmpfiles rules of the share roots and Media libraries
  (04 records and checks exactly the paths they name), the Samba guards and the sops file all
  come from `nixosConfigurations.nas` of the same flake revision as the image. Rebuild the
  image after any change to the NAS config.

## Someone at the box

As for the dry run, someone must be within reach of the power button: a hang between UGOS's
kexec and the image's initrd is not covered by the watchdog, and a power-off stays off
(`/proc/it86/startup` is "power off"). New for the cutover:

- **Between 03 and 05** a power cut longer than the UPS lasts, a panic or a watchdog reset
  stops in the **firmware setup** (BOOT_TO_FW_UI, see above). At the box: leave the setup
  without changing anything; UGOS then boots **on cleared pools**. Do not open UGOS's storage
  manager and let it "repair" anything; ssh in, launch the installer again (§2) and run the
  rollback (or carry on from 02, which holds the image again). If UGOS cannot mount pool2 and
  the tree in `/volume2/tmp` is out of reach, copy it from surface into any directory with
  700 MB free (the launcher runs from wherever it is, its before-pictures land next to it):
  `tar -chf - --mode=u+w -C result-installer . | ssh -F /dev/null jonaa@192.168.178.161 'mkdir -p /tmp/installer && tar -C /tmp/installer -xf -'`,
  then launch `/tmp/installer/launch-installer-from-ugos.sh` the same way. Without
  BOOT_TO_FW_UI (00 warns), UGOS boots on its own. Keep 03 → 05 short: 01, the closure, the tree
  and `05 --check` come before 03.
- **During 05**: nothing boots from the discard until systemd-boot and the rescue entry are on
  the new ESP (disko and a copy, about a minute); a reset there stops in the firmware setup too.
  The way forward from such a reset is the rollback, never 05 again: 05 cannot resume in a fresh
  boot (01 refuses a disk 05 started on, and 05 needs this boot's 01). With the rescue entry in
  place, boot the rescue installer and roll back with the image; before it, boot the USB stick
  (below). From the end of that first minute of 05 on, any reset boots the rescue installer
  (the preferred boot entry), reachable over ssh with fresh host keys (see "Step 06 and the
  rescue entry").
- **During the rollback's dd** (~15 min) a reset stops in the firmware setup; the UGOS on the
  disk is half-written. Have a USB stick with a NixOS installer ISO ready: boot it from the
  setup, stream the image as in "Rollback" but into
  `zstd -dc | dd of=/dev/disk/by-id/nvme-YSO128GTLCW-E3C-2_511250701135012045 bs=4M oflag=direct`,
  and delete the "Linux Boot Manager" entries with `efibootmgr -B -b <num>`. (The rollback
  re-flags the pools before the dd, so they are UGOS's already.)
- **Rescue boots have fresh host keys**: if someone is at the box, compare the fingerprint the
  console shows (`installer-host-key-fingerprints`) with the one ssh shows before streaming the
  decrypted image into it.

## 1. Before the day

1. A window outside 03:00–05:30 (the launcher refuses inside it, during restic or a scrub,
   and unless md1 is `[4/4] [UUUU]` and md2 `[1/1] [U]`). Phase 0 done: backups current, a
   restore verified.
2. `nas.storage.normalizeOwnership.paths` is set (`../cutover.nix`, from `../OWNERSHIP.md`);
   the image warns at build time and 04 refuses while it is empty.
3. Build the tree and the system on surface, copy the tree to pool2 (the launcher runs from
   there and writes UGOS's before-pictures next to itself; 05 checks that it is this build,
   takes the rescue entry's kernel and initrd from it and moves it to root's
   `/volume2/nixos-migration/installer`, where it stays for a later rollback):

   ```sh
   cd ~/Projects/deployments
   nix build path:.#nas-installer-kexec -o result-installer
   nix build path:.#nixosConfigurations.nas.config.system.build.toplevel -o result-nas
   tar -chf - --mode=u+w -C result-installer . | ssh -F /dev/null jonaa@192.168.178.161 \
     'mkdir -p /volume2/tmp/nixos-migration/installer && tar -C /volume2/tmp/nixos-migration/installer -xf -'
   ssh -F /dev/null jonaa@192.168.178.161 'cd /volume2/tmp/nixos-migration/installer && sha256sum -c SHA256SUMS'
   ```

   `/volume2/tmp` ages files out after 10 days: copy shortly before.
4. surface needs ~25 GB free for the new image (~21 GB as of the dry run), Jona's age identity
   (`~/.config/sops/age/keys.txt`), and the NAS's host keys in `~/.ssh/known_hosts` (it has
   them from UGOS).
5. The USB stick of "Someone at the box".

## 2. Launch (on UGOS)

Root on UGOS only exists through docker. A check run first: it runs every check, packs the
secrets, loads and unloads the image, deletes the secrets again, and changes nothing:

```sh
ssh -F /dev/null jonaa@192.168.178.161
docker run --rm -it --privileged --pid=host -v /:/host debian:12 \
  chroot /host /volume2/tmp/nixos-migration/installer/launch-installer-from-ugos.sh --check
docker run --rm -it --privileged --pid=host -v /:/host debian:12 \
  chroot /host /volume2/tmp/nixos-migration/installer/launch-installer-from-ugos.sh
```

It asks you to type `kexec`; agents pass `--yes`, and only after Jona approved the window.
UGOS shuts down cleanly (containers stop, pools unmount, md stops) and the ssh session drops.
The before-pictures (`pre-kexec-*.txt`, `pre-kexec-*-docker.txt`) land next to the launcher;
the first-boot helper compares the containers against them.

## 3. Connect

After ~2–5 min (the dry run's jump took 1 min 44 s):

```sh
ssh -F /dev/null root@192.168.178.161   # the NAS's own host key: no warning, no -o options
touch /run/installer-alive              # first, or it reboots into UGOS 20 min after boot
installer-status
```

`touch /run/installer-extend` holds the 8 h cap for 2 h per touch. Once 03 has run, the cap no
longer reboots anyway (held).

**Run 02–06 and the rollback without an image detached**: `installer-run <step> [args]` starts
the step as the unit `installer-<step>` and follows its log; a dropped ssh session (or the end
of an agent's ~10-minute command) only ends the following, never the step. `installer-wait
<step> [seconds]` blocks until it has ended (default 540 s; exit 2 means "still running, call
again"), prints the summary with its RESULT line and exits 0 only on PASS; `installer-status`
lists running steps. Steps that ask (02, 03) need `--yes` there. Two steps stay in the session
because their data comes through its pipe: 01 `stream` (a dropped session ends the stream and
01 with it: nothing is lost, take it again under a new name) and `rollback --restore-system-disk`
(a dropped session ends the dd half-way: the box is held and BOOT_TO_FW_UI armed, run the same
command again; the pools part is done by then and is skipped).

## 4. Procedure

| step | what to expect | if it fails | way back from here |
|---|---|---|---|
| `installer-00-preflight` | disks read-only (scsi_debug self-test: EPERM), no md/dm, LVM config, all by-ids, the system disk's size, thermal guard reading all 4 HDDs, IT87 watchdog pinged, **a writable it87 pwm channel** (it87 loaded here only on a pristine, unheld image; without one, a FAIL), the three host keys = the NAS's and in use by sshd, the sops recipient and a test decryption, smbpasswd (0600), EFI variables (`00-efibootmgr.txt`, the order the rollback restores) and whether BOOT_TO_FW_UI is offered | anything RO-related: `systemctl reboot`. Missing host keys: reboot, check the launcher's output | `systemctl reboot` = UGOS untouched |
| `installer-01-image-system-disk stream` | see "Step 01"; the second read hashes like the stream; GPT and every ext4/vfat partition clean; it refuses a system disk with disko's partitions (05 started on it: the first image is the way back) | see "Step 01". No 02 without it | `systemctl reboot` |
| `installer-run 02 --yes` | per member, md metadata recorded and the disk's GPT backed up (`02-gpt-*.sgdisk`, pull them to surface: the command is in the log); the five member partitions on the allowlist (from here on their whole disks are writable); md1 and md2 assembled **read-write** by UUID from their by-ids, complete, idle; exactly the two LVs, read-write, linear; both LVs with the UGACL bit (`0x4000000000000361`), label and fsid right; every superblock copy's flags and 8-byte tail recorded (`02-superblock-copies.txt`, printed); writes only on the member partitions (md's superblock and bitmap); held if a pool has no bit or the system disk has disko's partitions | a degraded or busy array: stop, reboot, let UGOS repair it | `systemctl reboot` = UGOS (md metadata updated, as by any assembly) |
| `installer-run 03 --yes` | refuses without a writable pwm channel, and unless every superblock copy of a flagged pool reads `0x4000000000000361` with `10 6f 9c ba 01 00 00 00`; held and BOOT_TO_FW_UI armed from the first btrfstune; pool2: `--ugacl 0` (<1 s), bit 62 cleared and nothing else (`0x361`) in every copy, the tail zeroed, ro mount, no corruption lines, its subvolumes; only then pool1 (~2 min, then ~100 s to mount); 30 unchanged files byte-identical with the latest restic snapshot (USB disk through a RAM snapshot; no disk, no key or too few unchanged files is a FAIL, `--restic-optional` makes it a warning); `/volume1`, `/home` (`/@home`), `/volume2` read-write; 02's records kept on pool2 (`cutover/02/`); quotas disabled (pool1: ~49 ms) | pool2 wrong: it stops before pool1. Anything wrong: the rollback | rollback (`--ugacl 1` on both), then reboot |
| `installer-run 04` | owner and mode of every path of the NAS's tmpfiles rules recorded; `~/.config/systemd/user` and `~/.local/share/systemd/timers` renamed `*.ugos`; docker's metadata tarred to `/volume1/nixos-migration/`; the share roots, homes and the nine Media libraries per those rules; Paperless/consume's ACL `g:admin:rwx` (access and default; its `getfacl` record first); `nas-normalize-ownership` with the list (records `/volume2/nixos-migration/ownership-before-*`); `chmod u+rwX` below `~/projects` (records `modes-before-*`); no root:root left in the listed trees; **every share's nas-smb-guard accepts**; every rule's path with the rule's owner and mode, jonaa can enter it and walk `~/projects`, create and delete in consume; ingo cannot enter the admin shares | read the log; fix, re-run (a part with a record applies it again) | rollback (it reverts all of 04), then reboot |
| `installer-05-install --check` | every guard of 05 (the EFI write test, the reviewed disk-deactivate, the tree once pool2 is mounted), nothing written to a disk. Run it before 03 already (it needs 00 and 01 only), and again after 04 | fix what it names | — |
| `installer-run 05 --system <toplevel> --image-verified <hash> --confirm-wipe nvme-YSO128GTLCW-E3C-2_511250701135012045` | see "Step 05" | disko or nixos-install failed: re-run 05 in the same boot (it unmounts what it mounted before), or roll back with the image | rollback with `--restore-system-disk`, then reboot |
| `installer-run 06` | ESP (systemd-boot, the fallback, one NixOS entry booting the installed system), fstab by partition label / fs UUID / label only, host keys and a test decryption with them, BootOrder starting with Linux Boot Manager on the new ESP, the rescue entry and its preference from 05, the guards again; NixOS as the one-shot; BOOT_TO_FW_UI clear; logs to pool2 and to the new disk; everything unmounted and stopped; reboot | fix and re-run (`--no-reboot` to look first) | before the reboot: rollback with the image. After: "Rollback" below |

Order: 00 → 01 → push the closure → `05 --check` → 02 → 03 → 04 → `05 --check` → 05 → 06.

### Step 01: a fresh image of the UGOS system disk

The dry run's image is days old by the cutover; 01 takes a new one, the rollback for
everything from 05 on. Pull it from surface (the dry run's 08 pipeline: zstd + age to Jona's
key, hashes taken on the NAS, the source read a second time, GPT and fsck on the NAS). A new
name each time, written to `.part` and renamed only when the stream is complete, so a second
run can never truncate a verified image:

```sh
d=ugos-system-nvme-YSO128GTLCW-E3C-2_511250701135012045-$(date +%Y%m%d-%H%M%S)-cutover
nas='ssh -F /dev/null root@192.168.178.161'
(set -o noclobber; umask 077; $nas installer-01-image-system-disk stream > ~/nas-migration/$d.img.zst.age.part) &&
  mv -n ~/nas-migration/$d.img.zst.age.part ~/nas-migration/$d.img.zst.age
$nas cat /run/installer/01-system-disk.sha256 > ~/nas-migration/$d.sha256
hosts/nas/dryrun/verify-image.sh --hashes ~/nas-migration/$d.sha256 ~/nas-migration/$d.img.zst.age |
  tee ~/nas-migration/$d.verify.txt
sed -n 's/^VERIFIED raw sha256 //p' ~/nas-migration/$d.verify.txt   # 05's --image-verified
```

`verify-image.sh` must end with `RESULT: PASS`, and only then prints the `VERIFIED` line: it
checks the stored file against the NAS's hashes, decodes every zstd frame and fscks what fits
in RAM (see the dry-run RUNBOOK). The dry run took 16.5 min to stream and 5 min to re-read.
Keep a second copy (e.g. on kaine) before 05. Once 05 has started, 01 refuses the disk: the
image taken before it is the only way back.

### The closure

Any time after 00, from surface (it lands in the installer's RAM store: ~5 GiB of 32):

```sh
NIX_SSHOPTS='-F /dev/null' nix copy --no-check-sigs --to ssh-ng://root@192.168.178.161 ./result-nas
```

05 installs exactly the toplevel the image was built with (`--allow-other-system` overrides)
and verifies every path of its closure against its hash first.

### Step 05: the system NVMe

Guards, all before the first write: 01 passed and `--image-verified` is the hash of
verify-image's `VERIFIED` line; the disko config names exactly the system NVMe's by-id and its
script no other device; disko's `disk-deactivate` (which the script runs on the device first)
is the reviewed one (pinned by hash in `default.nix`: a new disko stops here until someone
reviews it); the device has the expected model, serial and size, no holders, no md/LVM/pool
signature, no mount outside `/mnt`, no swap, is not the disk of an md member or of the USB
disk, and no other disk carries a `disk-system-*` partition label; the closure is complete and
valid; a scratch EFI variable can be written, read back and deleted (the firmware takes the
writes bootctl needs, after the kexec); the installer tree on pool2 is this build (complete by
its SHA256SUMS, the same `init=` as the running kernel); `--confirm-wipe` names the by-id.

Then: whatever an earlier run of 05 mounted or swapped on is undone first, the marker
`05-started` on pool2, the hold, the tree moved to `/volume2/nixos-migration/installer`, the
disk onto the allowlist, `blkdiscard` (or `blkdiscard -z`; neither working stops it), the
target's disko script (GPT, 1 GiB ESP, btrfs `@root @nix @log @swap`), and proof that the
filesystems are the fresh ones (an empty ESP, the label `nixos`, exactly those subvolumes;
disko's mkfs skips a partition where it still finds a signature). Then `bootctl install` and
the rescue entry (this installer's kernel and initrd, ~660 MiB, hashed like the tree's) as the
preferred boot entry (`LoaderEntryPreferred`: systemd-boot ranks it above loader.conf's
`preferred` NixOS generation, which NixOS writes with boot counting, and above any default):
**from here on a reset boots the rescue installer**, and BOOT_TO_FW_UI is cleared. Then UGOS's
host keys into `/mnt/etc/ssh` (0600), the smbpasswd to `/mnt/var/lib/nas-cutover/smbpasswd`
(0600), `nixos-install --system … --no-root-passwd --no-channel-copy`. Its activation decrypts
the sops secrets with the installed host key, its bootctl puts "Linux Boot Manager" first in
the boot order, and the rescue entry and its preference survive it. `--no-rescue` skips the
tree and the rescue entry (and leaves BOOT_TO_FW_UI armed until 06).

### Step 06 and the rescue entry

06 checks the rescue entry 05 made and the preference pointing at it, then makes NixOS the
**one-shot** (the only thing systemd-boot ranks higher). So the first NixOS boot is the only
one that does not fall back: if it never comes up (a panic, the watchdog, base.nix's health
gate failing: sshd up, lan0 addressed), the next boot is the installer, reachable over ssh
(with fresh host keys: then `-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null`, no
agent forwarding). **The preference stays until `nas-cutover-first-boot` passes** (§5): until
then every reboot, planned or not, boots the rescue installer. To give NixOS another try from
the rescue installer: `bootctl set-oneshot <its entry id>` (the file name in `loader/entries/`
without `+N-M`) and reboot; to leave the rescue for good, delete the preference
(`f=/sys/firmware/efi/efivars/LoaderEntryPreferred-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f;
chattr -i $f; rm $f`). The rescue entry takes ~660 MiB of the 1 GiB ESP, room for about five
distinct NixOS kernel+initrd pairs (~55 MiB each): `--finalize` (below) before many rebuilds
(the helper warns below 150 MiB free).

## 5. First boot

```sh
ssh -F /dev/null jonaa@192.168.178.161   # same host key as UGOS's
sudo nas-cutover-first-boot              # docker clean-up and start, then the verification
```

If jonaa's login hangs (his home is on pool1, which takes ~100 s to mount), log in as root
instead. At boot: the pools mount, `nas-roots-*` re-apply the rules, the smbpasswd is imported
into Samba's passdb once (`nas-cutover-smbpasswd`; every account of the file must land there),
docker starts the containers whose restart policy says so, jonaa's user units start (linger).
Docker may start right away: 04 fixed and checked the share roots before the boot, which is
what CUTOVER-NOTES-services.md wanted the masked first boot for.

The helper `docker rm -f`s the dropped containers (firefox-app-1, wyoming-whisper,
wyoming-canary, kokoro-onnx, wyoming_openai_onnx; firefox-app-1 has `restart: always` and is
up for the minutes in between), then `docker start`s exactly the containers that were Up in
UGOS's pre-kexec picture and are not running now (expected: Traefik and nas-watchdog, both
`unless-stopped`), logging each. No compose: Compose 5 would create missing services under
the directory's project name, may recreate networks over a changed config hash, pulls missing
images and prompts on a TTY. `/home/jonaa/firefly` and `~/projects/agent-bridge` are
Jona's: the helper lists them and never starts them; dockerd may, by their restart policy, as
on UGOS. Then it waits for the healthchecks (`--wait 10` minutes) and verifies: pools mounted
and stock, the roots and libraries 0770 jonaa:admin, every account of the import in passdb,
every share over SMB as jonaa (with his NT hash from passdb) and personal_folder as ingo, no
share refused by nas-smb-guard, docker on `/volume2/@docker` with overlay2, every container
that was up on UGOS up again, none unhealthy, the tailscale container running,
Paperless/consume's ACL and an SMB write and delete there as jonaa (Paperless chowns consume to
0:0 at every start; the ACL from 04 is how SMB writes there), `upsc ups0`, jonaa's user manager
with no unit shadowed from `~/.config/systemd/user`, the backup/scrub/btrbk timers scheduled,
the `::155` address on lan0, the ESP's free space, and a test push (sent; check the phone).
`RESULT: PASS` with warnings is the normal outcome (failed user units need their per-project
fixes, see CUTOVER-NOTES-services.md). Log: `/var/log/nas-cutover/`.

**A run that passes ends the rescue preference**: from then on reboots boot NixOS. Until then
every reboot boots the rescue installer, and that is the way out if NixOS is up but the pools
or docker are broken: leave the preference and reboot (or `bootctl set-oneshot
nas-installer-rescue.conf && systemctl reboot` once it is gone), then roll back from the
rescue installer (§6).

Once all is well (a reboot or two, the services fine): `sudo nas-cutover-first-boot --finalize`
removes the rescue entry from the ESP (it would crowd out NixOS generations) and the staged
smbpasswd copy. Keep `/volume2/nixos-migration` (records, state, the installer tree) and
`/volume1/nixos-migration` (the docker-meta tar) until the burn-in is over: the rollback needs
them. **security-watch runs with `DRY_RUN=1` during the burn-in** (`../user-services.nix`): a
real run would pull and recreate allowlisted containers and prune their `:sw-rollback` images,
which a later rollback to UGOS needs. Remove that line once the burn-in is over (after
`--finalize`). On this NAS it was removed on 2026-12-22, before `--finalize`: by then the data
(Immich 4 on the native Postgres, homes on the NVMe, Sonarr 5) had moved past any UGOS rollback.

## 6. Rollback

`installer-rollback-to-ugos` goes by what it finds (markers and records on pool2, the
superblock flags, disko's partitions on the system disk), is idempotent, holds the image while
it runs, and ends with the hold and BOOT_TO_FW_UI cleared and `systemctl reboot` safe. Without
an image it runs detached like the steps (`installer-run rollback --confirm rollback`); with
the image it reads from the session's stdin, so keep its output on surface (`… 2>&1 | tee
~/nas-migration/rollback-$(date +%F-%H%M).log`): once the pools are re-flagged, pool2 takes no
more logs. A run with a FAIL keeps the hold and BOOT_TO_FW_UI: fix what it names and run it
again. Only if a reboot must happen anyway (someone at the box, or it is the lesser evil),
clear BOOT_TO_FW_UI by hand first, or the box stops in the firmware setup:
`f=/sys/firmware/efi/efivars/OsIndications-8be4df61-93ca-11d2-aa0d-00e098032b8c; chattr -i $f;
rm $f` (`installer-status` then says "not armed").

| where you are | how back to UGOS |
|---|---|
| before 03 | `systemctl reboot`. UGOS is untouched (02 only updated the md superblocks) |
| after 03, before 05 | `installer-run rollback --confirm rollback`, then `systemctl reboot` |
| after 05 (also after 06, before the reboot) | from surface: `age -d -i ~/.config/sops/age/keys.txt ~/nas-migration/$d.img.zst.age \| ssh -F /dev/null root@192.168.178.161 installer-rollback-to-ugos --restore-system-disk --raw-sha256 <hash> --confirm rollback`, then `systemctl reboot` |
| after the first boot | as root on NixOS: `/volume2/nixos-migration/installer/launch-installer-from-ugos.sh` (05 kept the tree there; no docker needed; smbpasswd is optional there), then in the installer `installer-00-preflight`, `installer-run 02 --for-rollback --yes`, and the line above. NixOS's docker ran on the data-root, so the rollback also restores 04's docker-metadata tar |
| NixOS does not come up at all | a failed first boot (any reset after 05's first minute) lands in the rescue installer by itself; else, at the box, pick "NAS installer (rescue)" in the boot menu. Then as the line above |

What the rollback does, in this order: (1) the pools: 04 undone from its records (modes,
owners, roots, Paperless/consume's ACL, the renamed directories, with copies NixOS made in the
meantime moved to `*.nixos-<date>`; the installer tree back to `/volume2/tmp`; the docker
metadata if NixOS ran). A record 04 listed that is gone, or a revert that fails, stops it here,
before the flags: fix it and run again (the hold stays; `DR_FORCE=1` goes on). Records and
state then move to `/volume2/nixos-migration/rolled-back-<date>` so a later cutover starts
afresh, the pools are unmounted and get `ugreen-btrfstune --ugacl 1`, pool2 first: the old
flags plus bit 62 (`0x4000000000000361`), and every superblock copy must then read what 02
recorded before the cutover (flags and UGREEN's tail); otherwise it is a FAIL and the hold
stays. (2) With `--restore-system-disk`: the target checked by model, serial and size,
BOOT_TO_FW_UI armed, the zstd image from stdin onto the system NVMe (O_DIRECT), checked against
`--raw-sha256` while writing and in a second read, then `sgdisk -v` (UGOS's partition GUIDs
come back, so its EFI entry works again). Without it, a system disk with disko's partitions
stops the rollback, and an untouched one must pass `sgdisk -v`. (3) The "Linux Boot Manager"
entries deleted, 00's boot order restored (systemd-boot's entries dropped from it by their
description), systemd-boot's preferred, default and one-shot variables cleared. (4) LVs off,
md stopped, the allowlist emptied, the hold and BOOT_TO_FW_UI cleared. The pools come first so
that a rollback cut short never leaves UGOS on cleared pools: NixOS cannot mount pools with the
bit and boots past them. Run it again in the same boot after the image went back
(`installer-run 02 --for-rollback --yes` first: md is stopped by then): it needs no image, and
it still checks against what its first run cached in RAM (01's hash, 00's boot order, 02's
superblocks), since the state is gone by then.

**Not undone:** pool1's quotas stay disabled (UGOS's storage UI can enable them again; that
takes a rescan). After days on NixOS, also: a path component NixOS turned into a symlink stays
one (04's records go by path, `chown -h`); btrbk's snapshots stay (`@btrbk` on both pools);
files NixOS created lack `system.ugacl_self` (how UGOS's ACL layer treats them is untested); and
a container NixOS removed (the helper's `docker rm` of the dropped ones) has lost its RW layer
for good: the docker-metadata tar does not bring that back. Then on UGOS: `ugos-post-check.sh`
from the tree in `/volume2/tmp/nixos-migration/installer` (as for the dry run).

## Expected downtime

From the dry run's timings: UGOS's shutdown and the jump ~5 min, 00 ~2 min, 01 ~22 min
(stream + second read), 02 ~1 min, 03 ~10–30 min (pool1's clear ~2 min and mount ~100 s,
restic reads the slow SMR USB disk), 04 ~15–25 min (the inventory walked the same trees in
~11 min, then ~90k chowns), 05 ~10 min (closure verify, disko, the rescue entry,
nixos-install), 06 ~2 min, the first boot ~5 min plus the containers' healthchecks. About
1.5–2 h with every service down.

## What the VM test proves, and what it can't

`test.nix` runs the real launcher on a UGOS stand-in (booted through OVMF, holding fixed test
host keys and a UGOS-format smbpasswd) over the dry run's miniature replica: md1 RAID5 over 4
disks and md2, production UUIDs, names, labels, by-ids and MACs, the UGACL bit, root-owned
trees as UGOS's Samba left them (#recycle bins 0:0 777, `~/projects` with mode-000
node_modules and a 0200 dir, root-owned series in Media/Anime), mode-000 Media libraries, a
shadowing `~/.config/systemd/user`, a timer stamp, quotas on, a restic repo on the "USB" disk,
and a UGOS-like system disk. A "surface" VM on the same LAN segment pulls the image, verifies
it, copies the tree, pushes the closure and streams the image back, always with
StrictHostKeyChecking against the stand-in's key. Three cycles:

1. 00 → 04, then the rollback before 05 (02, 04 and the rollback detached: `installer-run`,
   `installer-wait`). The launcher packs the secrets and leaves none in /dev/shm; 00 finds the
   keys in use and the sops recipient; 02 saves the five GPTs, records every superblock copy
   (flags, UGREEN tail), and writes only the member partitions (a write to an HDD's p1, the
   system disk or the USB disk is EPERM, udev change events do not undo the allowlist); 03
   finds every copy as UGOS left it, arms BOOT_TO_FW_UI, clears pool2 before pool1 (every copy
   `0x361` and a zero tail after it), mounts, matches restic, disables quotas and holds the
   image (the dead-man and a heat episode do not reboot; the fake it87 channels go to 255); 04
   fixes roots and libraries, normalizes, chmods, gives consume its ACL, moves aside, tars
   docker's metadata, the records land in root-only 0700 directories, and every share's guard
   accepts. The rollback finds every superblock copy as before the cutover and clears
   BOOT_TO_FW_UI. After the reboot the stand-in finds both pools with the UGACL bit and **the
   owner/mode/type listing of every entry on both pools identical to the one taken at
   provisioning**, POSIX ACLs included (04's on consume is gone).
2. 00 → 05 (tree and closure copied in; `--check` first: the EFI write test, the tree, no raw
   hash printed; wrong tokens refused; `--image-verified` from verify-image's `VERIFIED`
   line): discard, disko, the fresh-filesystem checks, systemd-boot and the rescue entry as the
   preferred entry before nixos-install and still there after it, BOOT_TO_FW_UI cleared, the
   tree out of /volume2/tmp; 01 then refuses the disk. The rollback with the image streamed
   from surface: the pools get their bit back before the image is written, BOOT_TO_FW_UI is
   armed before the dd and cleared at the end, the tree goes back, **the system disk is
   byte-identical to the original**, the boot order is the one 00 recorded, a second run in
   the same boot needs no image, and the listing is identical again.
3. 00 → 06 and the reboot, BOOT_TO_FW_UI not armed. Host side, with the VM down: the USB disk
   is byte-identical, and every data disk is byte-identical **outside its md member
   partition** (GPT, `UGREEN-PRO` p1, the backup GPT), after all three cycles. That is what
   may change and what may not: md member partitions (md metadata, btrfs), the system disk
   (05). Then a second VM boots the same disks through OVMF from the system NVMe: systemd-boot
   from the EFI entry bootctl created, the installed toplevel, the health gate, the rescue
   still preferred, UGOS's host key, sops-nix secrets decrypted with it, the pools mounted,
   Samba with the imported UGOS hashes for every share (a former mode-000 library listed over
   SMB), ingo kept out of Archive, no guard refusal, jonaa's user units from /etc (not the
   UGOS copies), `::155` from SLAAC, docker on the old data-root, `nas-cutover-first-boot`
   PASS (consume's ACL, an SMB write and delete there, its push arriving) and only then the
   rescue no longer preferred. A first boot that dies before it is healthy lands in the
   rescue installer, whose 02 holds the image; `--finalize` removes the rescue entry.

It cannot prove: the real firmware's handling of the boot entry (06 checks BootOrder, and
bootctl also installs the fallback BOOTX64.EFI) and of BOOT_TO_FW_UI (OVMF offers it; no reset
happens while it is armed), EFI variables after UGOS's kexec (00 checks them first thing, 05
writes a scratch one), the 38 TB-scale timings, the real btrfstune on the real pools (the dry
run rehearsed it on overlays), UGREEN's quota trees, real containers against UGOS's stacks
(Paperless's chown of consume included), real SMB clients, the UPS, the fans under it87,
tailscale, a reset inside the two windows in which nothing boots, and how UGOS would react to
pools whose bit was cleared (it never sees them: the hold, the rollback, BOOT_TO_FW_UI).
