# VM test of the dry run, end to end on a miniature replica of the NAS storage stack.
#
#   nas     a stand-in for UGOS: same disk identities (model/serial -> production by-id names),
#           same NIC MAC and DMI product as the real box. First boot builds the replica
#           (md1 RAID5 over 4 HDDs + md2 single-leg RAID1 with the production UUIDs/names,
#           LVM with the production VG/LV names, btrfs with the production labels/UUIDs,
#           subvolumes, share roots root:root 000, a restic repo on the "USB" disk, then the
#           UGACL bit via `ugreen-btrfstune --ugacl 1`). Second boot runs the real launcher,
#           which kexecs into the dry-run image; the procedure then runs on it.
#   dryrun  the dry-run image itself (./default.nix + test-only bits), booted directly from
#           its netboot ramdisk to test the dead-man switches and the thermal guard.
#
# The core proof: the raw sha256 of every disk image, taken on the host, is identical before
# the first kexec and after every boot of the dry-run image.
{ pkgs, inputs }:
let
  inherit (pkgs) lib;
  facts = import ./facts.nix;
  ugreen-btrfs-progs =
    pkgs.ugreen-btrfs-progs or (pkgs.callPackage ../../../pkgs/ugreen-btrfs-progs.nix { });

  # name, MiB, QEMU device. ATA disks hang off one AHCI controller, like the real SATA bays.
  disks = [
    {
      name = "hdd1";
      mib = 160;
      ata = 0;
      disk = builtins.elemAt facts.hdds 0;
    }
    {
      name = "hdd2";
      mib = 160;
      ata = 1;
      disk = builtins.elemAt facts.hdds 1;
    }
    {
      name = "hdd3";
      mib = 160;
      ata = 2;
      disk = builtins.elemAt facts.hdds 2;
    }
    {
      name = "hdd4";
      mib = 160;
      ata = 3;
      disk = builtins.elemAt facts.hdds 3;
    }
    {
      name = "usb";
      mib = 256;
      ata = 4;
      disk = facts.usbDisk;
    }
    {
      name = "nvdata";
      mib = 320;
      ata = null;
      disk = facts.dataNvme;
    }
    {
      name = "nvsys";
      mib = 64;
      ata = null;
      disk = facts.systemNvme;
    }
  ];
  # SLAAC prefix on the :40 port, and the address the IPv6 token must form from it.
  ipv6TestPrefix = "2001:db8:178";
  ipv6TestAddress = "${ipv6TestPrefix}${lib.removePrefix "static:" facts.nic.ipv6Token}/64";
  # $DRYRUN_DISK_DIR is set by the test script, so both nodes attach the same image files.
  qemuOptions = [
    "-device ahci,id=ahci0"
    "-device i6300esb" # stands in for the IT87 watchdog
    # Both AQC113 ports, the unused :41 first: the real board's probe order, which is what
    # breaks a kernel-style ethN rename of the cabled :40 port.
    "-netdev user,id=port41,restrict=on"
    "-device virtio-net-pci,netdev=port41,mac=${facts.nic.mac2}"
    # A global (documentation) prefix: QEMU's default fec0::/64 is site-local, so its SLAAC
    # address would not be "scope global" like the Fritz!Box's prefix.
    "-netdev user,id=port40,restrict=on,ipv6-net=${ipv6TestPrefix}::/64"
    "-device virtio-net-pci,netdev=port40,mac=${facts.nic.mac}"
    ''-smbios "type=1,manufacturer=UGREEN,product=${facts.productName}"''
    "-rtc base=2026-11-01T12:00:00" # well outside the launcher's 03:00-05:30 refusal window
  ]
  ++ lib.concatMap (
    d:
    [
      ''-drive "file=$DRYRUN_DISK_DIR/${d.name}.img,if=none,id=${d.name},format=raw,cache=writeback"''
    ]
    ++ (
      if d.ata != null then
        [
          ''-device "ide-hd,bus=ahci0.${toString d.ata},drive=${d.name},serial=${d.disk.serial},model=${d.disk.model},rotation_rate=7200"''
        ]
      else
        [ ''-device "nvme,drive=${d.name},serial=${d.disk.serial},model=${d.disk.model}"'' ]
    )
  ) disks;

  vmBase = {
    memorySize = 4096;
    cores = 2;
    vlans = [ ];
    diskImage = null; # tmpfs root: the replica disks are the only block devices
    qemu.options = qemuOptions;
    qemu.networkingOptions = lib.mkForce [ ]; # only the NIC with the production MAC
  };

  byid = id: "/dev/disk/by-id/${id}";
  hddIds = map facts.ataId facts.hdds;
  md1Members = map (m: byid m) facts.md1.members;
  md2Members = map (m: byid m) facts.md2.members;
  lv = p: "/dev/mapper/${p.vg}-${p.lv}";
  password = "dryrun-test-only"; # restic password of the replica's repo (test data only)

  # Builds the replica the way UGOS would have left it. Runs on the stand-in only.
  provision = pkgs.writeShellApplication {
    name = "provision-replica";
    runtimeInputs = with pkgs; [
      gptfdisk
      mdadm
      lvm2
      btrfs-progs
      ugreen-btrfs-progs
      dosfstools
      e2fsprogs
      restic
      attr
      coreutils
      findutils
      gnugrep
      util-linux
      systemd
    ];
    text = ''
      udevadm settle
      part() { # <by-id> <p1 label> [p1 size]: p1 like UGOS's 15 GiB "UGREEN-PRO" (here 8 MiB), p2 the rest
        sgdisk --zap-all "$1"
        sgdisk -n1:2048:+"''${3:-8M}" -c1:"$2" -t1:8300 -n2:0:0 -c2:primary -t2:fd00 "$1"
      }
      for d in ${lib.escapeShellArgs (map byid (hddIds ++ [ (facts.nvmeId facts.dataNvme) ]))}; do
        part "$d" UGREEN-PRO
      done
      sys=${byid (facts.nvmeId facts.systemNvme)}
      sgdisk --zap-all "$sys"
      sgdisk -n1:2048:+16M -c1:kernel -t1:ef00 -n2:0:0 -c2:USER-DATA "$sys"
      usb=${byid (facts.ataId facts.usbDisk)}
      sgdisk --zap-all "$usb"
      sgdisk -n1:2048:0 -c1:primary "$usb"
      udevadm settle
      mkfs.vfat -n kernel "$sys-part1"
      mkfs.ext4 -q -L USER-DATA "$sys-part2"
      head -c 1M /dev/urandom | dd of="$sys-part2" bs=1M seek=8 conv=notrunc status=none

      mdadm --create /dev/md1 --run --metadata=1.2 --level=5 --raid-devices=4 --chunk=64 \
        --layout=left-symmetric --bitmap=internal --uuid=${facts.md1.uuid} \
        --homehost=NAS --name=UGREEN-DATA-x86_64-53AA08 ${lib.escapeShellArgs md1Members}
      mdadm --create /dev/md2 --run --metadata=1.2 --level=1 --raid-devices=1 --force \
        --uuid=${facts.md2.uuid} --homehost=NAS --name=UGREEN-DATA-x86_64-53AA08 ${lib.escapeShellArgs md2Members}
      mdadm --wait /dev/md1 /dev/md2 || true
      mdadm --detail /dev/md1 | grep -q 'Name : ${facts.mdName}'

      for p in 1 2; do
        case $p in
        1) vg=${facts.pool1.vg} lv=${facts.pool1.lv} label=${facts.pool1.label} uuid=${facts.pool1.fsUuid} ;;
        2) vg=${facts.pool2.vg} lv=${facts.pool2.lv} label=${facts.pool2.label} uuid=${facts.pool2.fsUuid} ;;
        esac
        pvcreate -y "/dev/md$p"
        vgcreate "$vg" "/dev/md$p"
        lvcreate -y -l 100%FREE -n "$lv" "$vg"
        udevadm settle
        # Feature set of the UGOS-made pools (incompat 0x361): no block-group-tree.
        mkfs.btrfs -q -f -L "$label" -U "$uuid" -O ^block-group-tree "/dev/mapper/$vg-$lv"
      done

      mkdir -p /volume1 /volume2 /mnt/usb
      mount ${lv facts.pool1} /volume1
      mount ${lv facts.pool2} /volume2

      cd /volume1 || exit 1
      for s in Media Projects Resources Paperless Archive Games @snapshot @home @home/jonaa @home/ingo; do
        btrfs -q subvolume create "$s"
      done
      mkdir -p Media/Photos/library/admin/2026/10 Paperless/media/documents/originals \
        @home/jonaa/documents Archive/stuff Projects/demo Games/Saves Resources/fonts
      for i in $(seq 25); do head -c $((4096 + i * 1531)) /dev/urandom >"Media/Photos/library/admin/2026/10/IMG_$i.jpg"; done
      for i in $(seq 15); do head -c $((8192 + i * 977)) /dev/urandom >"Paperless/media/documents/originals/$(printf %07d "$i").pdf"; done
      for i in $(seq 10); do head -c $((2048 + i * 101)) /dev/urandom >"@home/jonaa/documents/note-$i.txt"; done
      head -c 5000 /dev/urandom >"Paperless/media/documents/originals/weird [1].pdf" # glob-unsafe: never sampled
      head -c 70000 /dev/urandom >Archive/stuff/blob
      find Media Paperless Archive Projects Games Resources @home -mindepth 1 -exec touch -h -d '2026-10-01 10:00:00' {} +
      chown -R 1000:10 Media/Photos Paperless/media Archive/stuff Projects/demo Games/Saves Resources/fonts @home/jonaa
      chown 1001:10 @home/ingo
      # Written as root, like UGOS's `admin users = @admin` SMB writes; inside the nested
      # @home/jonaa subvolume, so step 05c must cross subvolumes to find it.
      mkdir -p @home/jonaa/.config/systemd/user @home/jonaa/#recycle Paperless/consume
      mkdir -p @snapshot/share_folder/Archive @snapshot/home_folder/jonaa
      btrfs -q subvolume snapshot -r Archive @snapshot/share_folder/Archive/2026-10-31
      btrfs -q subvolume snapshot -r @home/jonaa @snapshot/home_folder/jonaa/2026-10-31
      # Share roots as a stock kernel will see them: root:root 000, plus an inert xattr.
      for s in ${lib.escapeShellArgs facts.pool1.shareRoots}; do
        chown root:root "$s"
        chmod 000 "$s"
      done
      setfattr -n user.dryrun.ugacl_stand_in -v inert Media

      cd /volume2 || exit 1
      btrfs -q subvolume create Unsorted
      btrfs -q subvolume create @nix
      btrfs -q subvolume snapshot -r Unsorted @Unsorted-2026-10-31
      mkdir -p docker/restic docker/immich @docker/containers
      printf '%s\n' ${password} >docker/restic/backup.key
      chmod 600 docker/restic/backup.key
      printf 'RESTIC_REPO_SUBDIR=restic\nRESTIC_USB_LABEL=${facts.usbLabel}\n' >docker/restic/restic.env
      head -c 30000 /dev/urandom >docker/immich/state
      chown root:root Unsorted
      chmod 000 Unsorted
      btrfs quota enable /volume2
      btrfs quota rescan -w /volume2

      mkfs.btrfs -q -f -L ${facts.usbLabel} "$usb-part1"
      mount "$usb-part1" /mnt/usb
      export RESTIC_REPOSITORY=/mnt/usb/restic RESTIC_PASSWORD_FILE=/volume2/docker/restic/backup.key RESTIC_CACHE_DIR=/tmp/restic-cache
      restic init
      restic backup --tag scheduled /volume1/@home/jonaa /volume1/Media/Photos /volume1/Paperless /volume2/docker
      # Changed after the snapshot: step 05 must skip these, not report them as corruption.
      echo changed >>/volume1/Media/Photos/library/admin/2026/10/IMG_1.jpg
      echo changed >>/volume1/@home/jonaa/documents/note-1.txt
      head -c 9000 /dev/urandom >/volume1/Paperless/media/documents/originals/new-after-backup.pdf

      cd /
      umount /mnt/usb /volume1 /volume2
      for p in ${lv facts.pool1} ${lv facts.pool2}; do
        ugreen-btrfstune --ugacl 1 "$p"
        btrfs inspect-internal dump-super "$p" | grep -q '^incompat_flags.*${facts.incompatUgacl}$'
      done
      vgchange -an ${facts.pool1.vg} ${facts.pool2.vg}
      mdadm --stop /dev/md1 /dev/md2
      sync
      echo "replica ready"
    '';
  };

  # The VM has no hwmon sensors: fake the ones the thermal guard reads, at a given °C for HDDs.
  fakeSensors = pkgs.writeShellApplication {
    name = "dryrun-test-fake-sensors";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      hdd=''${1:?HDD temperature in °C}
      root=/run/dryrun-test-hwmon
      i=0
      for id in ${lib.escapeShellArgs hddIds}; do
        d=$(basename "$(readlink -f /dev/disk/by-id/"$id")")
        mkdir -p "$root/hwmon$i/device/block/$d"
        echo drivetemp >"$root/hwmon$i/name"
        echo $((hdd * 1000)) >"$root/hwmon$i/temp1_input"
        i=$((i + 1))
      done
      mkdir -p "$root/hwmon$i" "$root/hwmon$((i + 1))"
      echo nvme >"$root/hwmon$i/name"
      echo 41000 >"$root/hwmon$i/temp1_input"
      echo coretemp >"$root/hwmon$((i + 1))/name"
      echo "Package id 0" >"$root/hwmon$((i + 1))/temp1_label"
      echo 45000 >"$root/hwmon$((i + 1))/temp1_input"
    '';
  };

  # Independent checks, not the procedure's own: every sd*/nvme* disk and partition is RO,
  # and no md/dm device exists.
  assertIdle = pkgs.writeShellApplication {
    name = "dryrun-test-assert-idle";
    runtimeInputs = with pkgs; [
      util-linux
      gawk
      gnugrep
    ];
    text = ''
      n=0
      while read -r name type; do
        [[ $name == sd* || $name == nvme* ]] || continue
        [[ $type == disk || $type == part ]] || continue
        [[ $(blockdev --getro "/dev/$name") == 1 ]] || { echo "/dev/$name is writable"; exit 1; }
        n=$((n + 1))
      done < <(lsblk -rno NAME,TYPE)
      ((n >= 14)) || { echo "only $n disks/partitions found"; exit 1; }
      shopt -s nullglob
      virt=(/sys/block/md* /sys/block/dm-*)
      if ((''${#virt[@]} > 0)); then
        echo "md/dm devices exist: ''${virt[*]}"
        exit 1
      fi
      echo "$n physical devices read-only, no md/dm"
    '';
  };

  # 0 sectors written to and discarded from every physical disk since this boot.
  assertNoWrites = pkgs.writeShellApplication {
    name = "dryrun-test-assert-no-writes";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      for s in /sys/block/sd*/stat /sys/block/nvme*n*/stat; do
        read -r -a f <"$s"
        if ((f[4] + f[6] + f[11] + f[13] != 0)); then
          echo "$s: write ios/sectors ''${f[4]}/''${f[6]}, discard ios/sectors ''${f[11]}/''${f[13]}"
          exit 1
        fi
      done
      echo "no writes or discards on any physical disk"
    '';
  };
in
pkgs.testers.runNixOSTest {
  name = "nas-dryrun";

  nodes.nas =
    { pkgs, ... }:
    {
      virtualisation = vmBase;
      boot.swraid.enable = false; # the stand-in never assembles anything by itself
      # UGOS runs its IT87 watchdog like this; the launcher arms it across the kexec.
      systemd.settings.Manager.RuntimeWatchdogSec = "20min";
      environment.systemPackages = [
        provision
        pkgs.mdadm
        pkgs.btrfs-progs
      ];
    };

  nodes.dryrun =
    { config, lib, ... }:
    {
      imports = [ ./default.nix ];
      virtualisation = vmBase // {
        # Boot exactly like the real image: tmpfs root + squashfs store from the netboot ramdisk.
        fileSystems = lib.mkForce { };
        mountHostNixStore = false;
        directBoot.initrd = "${config.system.build.netbootRamdisk}/initrd";
      };
      hardware.firmware = lib.mkForce [ ]; # no iGPU in the VM
      environment.systemPackages = [
        fakeSensors
        assertIdle
        assertNoWrites
      ];
      nasDryrun = {
        watchdogModule = "i6300esb";
        facts = {
          DR_WATCHDOG_IDENTITY = "i6300ESB timer";
          DR_POOL1_SUBVOLS = "12";
          DR_COW_POOL1 = "256M";
          DR_COW_POOL2 = "256M";
          DR_COW_MEMBER = "64M";
          DR_COW_TMPFS = "900M";
          DR_POOL1_CHECK_TIMEBOX = "10min";
          DR_HWMON_ROOT = "/run/dryrun-test-hwmon";
          DR_THERMAL_INTERVAL = "3";
        };
      };
    };

  testScript =
    { nodes, ... }:
    let
      tree = nodes.dryrun.system.build.dryrunTree;
      firstHddPart1 = byid "${builtins.head hddIds}-part1";
      nvmePart1 = byid "${facts.nvmeId facts.dataNvme}-part1";
      sysDisk = byid (facts.nvmeId facts.systemNvme);
    in
    ''
      import hashlib
      import os
      import pathlib

      disk_dir = pathlib.Path(nas.state_dir).parent / "dryrun-disks"
      disk_dir.mkdir(exist_ok=True)
      os.environ["DRYRUN_DISK_DIR"] = str(disk_dir)
      for name, mib in [${lib.concatMapStringsSep ", " (d: ''("${d.name}", ${toString d.mib})'') disks}]:
          with open(disk_dir / f"{name}.img", "wb") as f:
              f.truncate(mib << 20)


      def disk_hashes():
          out = {}
          for p in sorted(disk_dir.glob("*.img")):
              h = hashlib.sha256()
              with open(p, "rb") as f:
                  for chunk in iter(lambda: f.read(1 << 20), b""):
                      h.update(chunk)
              out[p.name] = h.hexdigest()
          return out


      def assert_disks_unchanged(when):
          now = disk_hashes()
          changed = [n for n in before if now[n] != before[n]]
          assert not changed, f"{when}: disk images changed: {changed}"
          print(f"{when}: all {len(now)} disk images byte-identical")


      with subtest("provision the replica on the UGOS stand-in"):
          nas.start()
          nas.wait_for_unit("multi-user.target")
          nas.succeed("provision-replica >&2")
          nas.shutdown()
      before = disk_hashes()
      print(before)

      with subtest("the real launcher kexecs from the stand-in into the dry-run image"):
          nas.start()
          nas.wait_for_unit("multi-user.target")
          # Like copying the tree to /volume2/tmp (symlinks kept: the store is shared, RAM is not).
          nas.succeed("cp -r ${tree} /root/dryrun")
          nas.succeed("/root/dryrun/launch-from-ugos.sh --check >&2")
          assert_disks_unchanged("on the stand-in, before the kexec")
          nas.execute("/root/dryrun/launch-from-ugos.sh --yes >&2 &", check_return=False)
          nas.connected = False
          nas.connect()
          nas.wait_for_unit("multi-user.target")
          nas.succeed('[ "$(hostname)" = nas-dryrun ]')
          nas.succeed("grep -q 'init=${nodes.dryrun.system.build.toplevel}/init' /proc/cmdline")

      with subtest("NICs named by MAC despite the probe order: lan0 = :40 with the static address"):
          lan1_pci = nas.succeed("basename $(readlink -f /sys/class/net/lan1/device)").strip()
          lan0_pci = nas.succeed("basename $(readlink -f /sys/class/net/lan0/device)").strip()
          assert lan1_pci < lan0_pci, f"the :41 port ({lan1_pci}) must enumerate first ({lan0_pci})"
          nas.succeed("test \"$(cat /sys/class/net/lan0/address)\" = ${facts.nic.mac}")
          nas.succeed("test \"$(cat /sys/class/net/lan1/address)\" = ${facts.nic.mac2}")
          nas.wait_until_succeeds("ip -4 -br addr show dev lan0 | grep -q ' ${facts.nic.address}'", timeout=60)
          nas.succeed("! ip -4 addr show dev lan1 | grep inet >/dev/null")
          # Named and configured by our files (matched by MAC); networkd leaves lan1 alone.
          nas.succeed("networkctl status --no-pager lan0 | grep -E 'Link File: .*/10-lan0[.]link' >/dev/null")
          nas.succeed("networkctl status --no-pager lan0 | grep -E 'Network File: .*/10-lan0[.]network' >/dev/null")
          nas.succeed("networkctl status --no-pager lan1 | grep -E 'Link File: .*/10-lan1[.]link' >/dev/null")
          nas.succeed("test \"$(networkctl list --no-legend --no-pager lan1 | awk '{print $NF}')\" = unmanaged")
          # SLAAC on the advertised prefix forms the address from the token, and no privacy
          # (temporary) address appears next to it.
          nas.wait_until_succeeds("ip -6 addr show dev lan0 scope global | grep ' ${ipv6TestAddress} ' >/dev/null", timeout=60)
          nas.succeed("! ip -6 addr show dev lan0 | grep temporary >/dev/null")
          print(nas.succeed("ip -6 addr show dev lan0"))

      with subtest("all physical disks read-only, nothing assembled or activated"):
          nas.succeed("touch /run/dryrun-alive")
          nas.succeed("dryrun-test-assert-idle >&2")
          nas.succeed("udevadm trigger --action=add --subsystem-match=block && udevadm settle")
          nas.succeed("udevadm trigger --action=change --subsystem-match=block && udevadm settle")
          nas.succeed("dryrun-test-assert-idle >&2")
          for dev in ["${firstHddPart1}", "${nvmePart1}", "${sysDisk}"]:
              out = nas.fail(f"dd if=/dev/zero of={dev} bs=4096 count=1 oflag=direct conv=notrunc 2>&1")
              assert "Operation not permitted" in out, out
          nas.succeed("lvmconfig --typeconfig full global/event_activation | grep -qx 'event_activation=0'")
          nas.succeed("dryrun-test-assert-no-writes >&2")

      with subtest("procedure 00-05 on the replica"):
          nas.succeed("dryrun-test-fake-sensors 35")
          nas.wait_until_succeeds("grep -q '^hdd ' /run/dryrun/thermal.status", timeout=60)
          nas.succeed("dryrun-00-preflight >&2")
          nas.succeed("dryrun-01-assemble-ro >&2")
          nas.succeed("! journalctl -b -q -u 'lvm-activate-*' | grep -q .")
          nas.succeed("dryrun-02-expect-mount-failure >&2")
          nas.succeed("dryrun-03-overlay >&2")
          nas.succeed("dryrun-04-clear-on-overlay --check-pool1 >&2")
          nas.wait_until_succeeds("test -e /run/dryrun/04-check-pool1.rc", timeout=600)
          nas.succeed("cat /run/dryrun/04-check-pool1.log >&2; grep -qx 0 /run/dryrun/04-check-pool1.rc")
          nas.succeed("dryrun-05-mount-verify >&2")
          nas.succeed("grep -c . /run/dryrun/05-restic-selected.txt | grep -qx 30")
          nas.succeed("grep -q 'is .d---------' /run/dryrun/05-mount-verify.log")
          nas.succeed("findmnt -n -o SOURCE /run/dryrun/mnt/usb | grep -qx /dev/mapper/drm-usb")

      with subtest("05b quota disable on the COW, 05c ownership inventory"):
          nas.succeed("dryrun-05b-qgroups >&2")
          nas.succeed("grep -q 'pool2: btrfs quota disable took' /run/dryrun/05b-qgroups.log")
          nas.succeed("dryrun-05c-ownership >&2")
          nas.wait_until_succeeds("! systemctl is-active --quiet dryrun-inventory", timeout=300)
          nas.succeed("dryrun-05c-ownership >&2")
          nas.succeed("grep -q '^done' /run/dryrun/05c/pool1-@home.status")
          nas.succeed("zstd -dc /run/dryrun/05c/pool1-@home.txt.zst | grep -q ' jonaa/.config/systemd/user$'")
          nas.succeed(
              "zstd -dc /run/dryrun/05c/pool1-Paperless.txt.zst"
              " | grep -qx '0:0 644 f media/documents/originals/new-after-backup.pdf'"
          )
          nas.succeed("grep -q '#recycle' /run/dryrun/05c-key-paths.txt && test -s /run/dryrun/05c-summary.txt")

      with subtest("08 streams the system disk with matching hashes"):
          nas.succeed("dryrun-08-image-system-disk stream > /tmp/system.img.zst")
          nas.succeed("zstd -q -t /tmp/system.img.zst")
          raw = nas.succeed("cut -d' ' -f1 /run/dryrun/08-system-disk.raw.sha256").strip()
          zst = nas.succeed("cut -d' ' -f1 /run/dryrun/08-system-disk.zst.sha256").strip()
          assert nas.succeed("zstd -dc /tmp/system.img.zst | sha256sum").split()[0] == raw
          assert nas.succeed("sha256sum < ${sysDisk}").split()[0] == raw
          assert nas.succeed("sha256sum < /tmp/system.img.zst").split()[0] == zst

      with subtest("09 tears down and proves nothing changed"):
          nas.succeed("dryrun-09-teardown >&2")
          nas.succeed("dryrun-test-assert-idle >&2")
          nas.succeed("dryrun-test-assert-no-writes >&2")
          nas.execute("systemctl reboot >&2 &", check_return=False)
          nas.wait_for_shutdown()
          assert_disks_unchanged("after the full procedure")

      with subtest("dead-man: no /run/dryrun-alive -> reboot"):
          # Nothing touches the VM: the console alone shows the timer firing and the reboot.
          os.environ["QEMU_KERNEL_PARAMS"] = "dryrun.alive=60s"
          dryrun.start()
          dryrun.wait_for_console_text("dead-man\\(alive\\): no /run/dryrun-alive")
          dryrun.wait_for_shutdown()

      with subtest("dead-man: alive and extend keep it up, the cap reboots without extend"):
          os.environ["QEMU_KERNEL_PARAMS"] = "dryrun.alive=120s dryrun.cap=150s dryrun.cap_recheck=20s dryrun.cap_grace=5"
          dryrun.start()
          dryrun.wait_for_unit("multi-user.target")
          dryrun.succeed("touch /run/dryrun-alive /run/dryrun-extend")
          dryrun.succeed("systemctl cat dryrun-deadman-alive.timer | grep -qx 'OnBootSec=120s'")
          # Both triggers must survive the override (an empty On*Sec= resets all of them).
          dryrun.succeed("systemctl show -p TimersMonotonic dryrun-deadman-cap.timer | grep -q 'OnBootUSec.*2min 30s'")
          dryrun.succeed("systemctl show -p TimersMonotonic dryrun-deadman-cap.timer | grep -q 'OnUnitActiveUSec.*20s'")
          dryrun.wait_until_succeeds("journalctl -b -u dryrun-deadman-alive | grep -q 'present, staying up'", timeout=180)
          dryrun.wait_until_succeeds("journalctl -b -u dryrun-deadman-cap | grep -q 'dryrun-extend present'", timeout=180)
          dryrun.succeed("rm /run/dryrun-extend")
          dryrun.wait_for_console_text("dead-man\\(cap\\): maximum runtime reached, rebooting")
          dryrun.wait_for_shutdown()

      with subtest("thermal guard: two hot samples -> reboot"):
          os.environ["QEMU_KERNEL_PARAMS"] = ""
          dryrun.start()
          dryrun.wait_for_unit("multi-user.target")
          dryrun.succeed("touch /run/dryrun-alive && dryrun-test-fake-sensors 35")
          dryrun.wait_until_succeeds("grep -q '^hdd .* 35000$' /run/dryrun/thermal.status", timeout=60)
          dryrun.succeed("sleep 10 && systemctl is-active dryrun-thermal-guard")  # 35 °C: no trip
          dryrun.succeed("dryrun-test-fake-sensors 55")
          dryrun.wait_for_console_text("thermal guard: over the limit")
          dryrun.wait_for_shutdown()

      assert_disks_unchanged("after every boot of the dry-run image")
    '';
}
