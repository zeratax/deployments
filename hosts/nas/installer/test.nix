# VM test of the cutover, end to end, on the dry run's miniature replica of the NAS (production
# md/LVM/btrfs UUIDs, names and labels, disk by-ids, NIC MACs, the UGACL bit set; root-owned
# trees as UGOS's Samba left them, mode-000 Media libraries, a UGOS-like system disk).
#
#   nas        the UGOS stand-in: provisions the replica once, then runs the real launcher (it
#              packs its host keys and smbpasswd into the initrd) and kexecs into the installer.
#              Booted through OVMF, so the installer inherits EFI variables like on the box.
#   installer  the installer image itself (./default.nix + test bits); never started on its
#              own, the nas VM kexecs into it.
#   surface    the operator's laptop on the LAN: pulls the system-disk image (01) and checks it
#              with verify-image.sh, pushes the NixOS closure (nix copy), streams the image back
#              for the rollback. It knows the NAS's host key, so every ssh also proves the keys
#              made it into the installer.
#   installed  the same disks booted through OVMF from the system NVMe: the installed NixOS.
#
# Three cycles: (1) 00-04, then the rollback before 05; (2) 00-05, then the rollback with the
# image; (3) 00-06 and the first boot of the installed system, its first-boot helper, the
# rescue entry catching a failed first boot, and --finalize. Proofs on the host side, with the
# VM down: the USB disk byte-identical, every data disk byte-identical outside its md member
# partition, the system disk byte-identical after the image rollback; and after each rollback
# the owner/mode listing of every file on both pools equals the one taken at provisioning.
{ pkgs, inputs }:
let
  inherit (pkgs) lib;
  facts = import ../dryrun/facts.nix;
  ugreen-btrfs-progs =
    pkgs.ugreen-btrfs-progs or (pkgs.callPackage ../../../pkgs/ugreen-btrfs-progs.nix { });

  # ---- the test's identities: UGOS's host keys, its smbpasswd, Jona's age key, surface's ssh
  # key, and the NAS secrets for the installed system, encrypted to the "UGOS" host key.
  identity =
    pkgs.runCommand "installer-test-identity"
      {
        nativeBuildInputs = with pkgs; [
          openssh
          ssh-to-age
          age
          sops
          openssl
        ];
      }
      ''
        mkdir -p $out
        export HOME=$TMPDIR
        for t in ed25519 ecdsa rsa; do
          ssh-keygen -q -t $t -N "" -C test-nas -f $out/ssh_host_''${t}_key
          awk '{print $1, $2}' $out/ssh_host_''${t}_key.pub >> $out/hostkeys.expected
        done
        ssh-to-age < $out/ssh_host_ed25519_key.pub > $out/nas-recipient
        age-keygen -o $out/jona.key 2>/dev/null
        age-keygen -y $out/jona.key > $out/jona-recipient
        ssh-keygen -q -t ed25519 -N "" -C surface-test -f $out/surface_root
        cat > secrets.yaml <<EOF
        jonaa-password-hash: '$(openssl passwd -6 -salt installertest test-only)'
        ha-url: http://127.0.0.1:8123/
        ha-token: test-token
        ha-notify-target: mobile_app_test
        nut-upsd-password: test-only
        paperless-env: |
          PAPERLESS_SECRET_KEY='installer-test-key-0123456789abcdef'
        EOF
        sops --encrypt --age "$(cat $out/nas-recipient)" secrets.yaml > $out/secrets.yaml
        # UGOS's smbpasswd format; jonaa and ingo with the NT hash of "test-only".
        nt=$(printf 't\0e\0s\0t\0-\0o\0n\0l\0y\0' | openssl dgst -md4 -provider legacy -provider default | awk '{print toupper($2)}')
        for u in jonaa:1000 ingo:1001; do
          printf '%s:XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX:%s:[U          ]:LCT-6720A3B1:\n' "$u" "$nt" >> $out/smbpasswd
        done
      '';

  # ---- the system the test installs: nixosConfigurations.nas's modules, plus what a VM needs.
  fakeHa = pkgs.writeText "fake-ha.py" ''
    import http.server
    import json


    class Handler(http.server.BaseHTTPRequestHandler):
        def do_POST(self):
            body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
            with open("/var/lib/fake-ha/requests.jsonl", "a") as log:
                log.write(json.dumps({"path": self.path, "body": json.loads(body)}) + "\n")
            self.send_response(200)
            self.end_headers()

        def log_message(self, *args):
            pass


    http.server.HTTPServer(("127.0.0.1", 8123), Handler).serve_forever()
  '';
  testTarget = inputs.nixpkgs-nas.lib.nixosSystem {
    system = "x86_64-linux";
    specialArgs = { inherit inputs; };
    modules = [
      ../default.nix
      (
        { lib, modulesPath, ... }:
        {
          imports = [
            (modulesPath + "/testing/test-instrumentation.nix")
            (modulesPath + "/profiles/qemu-guest.nix")
          ];
          # What a VM does not have.
          hardware.enableRedistributableFirmware = lib.mkForce false;
          hardware.cpu.intel.updateMicrocode = lib.mkForce false;
          hardware.graphics.enable = lib.mkForce false;
          nas.fans.enable = false;
          boot.initrd.kernelModules = [ "i6300esb" ]; # the VM's watchdog (it87_wdt finds no chip)
          # The NAS secrets, encrypted to the stand-in's ed25519 host key: sops-nix decrypts them
          # at the first boot with the key the installer carried over, as on the box.
          sops.secrets = lib.genAttrs [
            "ha-notify-target"
            "ha-token"
            "ha-url"
            "jonaa-password-hash"
            "nut-upsd-password"
            "paperless-env"
          ] (_: { sopsFile = lib.mkForce "${identity}/secrets.yaml"; });
          # (validation reads the file at evaluation time; it is generated by the test)
          sops.validateSopsFiles = false;
          # Home Assistant's notify API, as tests/fake-ha.nix has it (without its sops bypass).
          systemd.services.fake-ha = {
            wantedBy = [ "multi-user.target" ];
            serviceConfig = {
              ExecStart = "${pkgs.python3}/bin/python3 ${fakeHa}";
              StateDirectory = "fake-ha";
            };
          };
          # The 8 GiB swapfile does not fit the test's system disk.
          disko.devices.disk.system.content.partitions.root.content.subvolumes."@swap".swap.swapfile.size =
            lib.mkForce "64M";
          # No real containers in the replica: nothing to remove, nothing to start.
          nas.cutover = {
            manualStacks = lib.mkForce [ "/home/jonaa/firefly" ];
            droppedContainers = lib.mkForce [ "firefox-app-1" ];
          };
          # The test's normalization list: the production list (cutover.nix) applies as it is.
        }
      )
    ];
  };
  target = testTarget.config.system.build.toplevel;

  # systemd-boot's LoaderEntryPreferred naming the rescue entry, written as 05 writes it (bootctl
  # has no verb for it): attributes, the id as UTF-16LE, a NUL; one write into efivarfs.
  loaderVar = name: "/sys/firmware/efi/efivars/${name}-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f";
  preferRescue =
    "printf '\\x07\\x00\\x00\\x00${
      lib.concatMapStrings (c: "${c}\\x00") (lib.stringToCharacters "nas-installer-rescue.conf")
    }\\x00\\x00' > /tmp/prefer && cat /tmp/prefer > ${loaderVar "LoaderEntryPreferred"}";

  # ---- disks: production identities, miniature sizes ----------------------------------------
  sysBytes = 5 * 1024 * 1024 * 1024;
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
      mib = 1536; # pool2 holds the installer tree (06 copies its kernel and initrd to the ESP)
      ata = null;
      disk = facts.dataNvme;
    }
    {
      name = "nvsys";
      mib = sysBytes / 1024 / 1024;
      ata = null;
      disk = facts.systemNvme;
    }
  ];
  diskOptions = lib.concatMap (
    d:
    [ ''-drive "file=$INSTALLER_DISK_DIR/${d.name}.img,if=none,id=${d.name},format=raw,cache=writeback"'' ]
    ++ (
      if d.ata != null then
        [
          ''-device "ide-hd,bus=ahci0.${toString d.ata},drive=${d.name},serial=${d.disk.serial},model=${d.disk.model},rotation_rate=7200"''
        ]
      else
        [ ''-device "nvme,drive=${d.name},serial=${d.disk.serial},model=${d.disk.model}"'' ]
    )
  ) disks;
  boardOptions = [
    "-device ahci,id=ahci0"
    "-device i6300esb" # stands in for the IT87 watchdog
    ''-smbios "type=1,manufacturer=UGREEN,product=${facts.productName}"''
  ];
  # The UGOS stand-in and the installer: the cabled :40 port on the LAN with surface (vlan 1),
  # the unused :41 port first, as the board probes them.
  nasQemu =
    boardOptions
    ++ [
      "-netdev user,id=port41,restrict=on"
      "-device virtio-net-pci,netdev=port41,mac=${facts.nic.mac2}"
      ''-netdev "vde,id=port40,sock=$QEMU_VDE_SOCKET_1"''
      "-device virtio-net-pci,netdev=port40,mac=${facts.nic.mac}"
      "-rtc base=2026-11-01T12:00:00" # outside the launcher's 03:00-05:30 refusal window
    ]
    ++ diskOptions;
  # The installed system: :40 on a user net with a global IPv6 prefix, for the ::155 address.
  ipv6TestPrefix = "2001:db8:178";
  installedQemu =
    boardOptions
    ++ [
      "-netdev user,id=port41,restrict=on"
      "-device virtio-net-pci,netdev=port41,mac=${facts.nic.mac2}"
      "-netdev user,id=port40,restrict=on,ipv6-net=${ipv6TestPrefix}::/64"
      "-device virtio-net-pci,netdev=port40,mac=${facts.nic.mac}"
    ]
    ++ diskOptions;

  byid = id: "/dev/disk/by-id/${id}";
  hddIds = map facts.ataId facts.hdds;
  md1Members = map byid facts.md1.members;
  md2Members = map byid facts.md2.members;
  lv = p: "/dev/mapper/${p.vg}-${p.lv}";
  password = "installer-test-only"; # restic password of the replica's repo

  # ---- the replica, the way UGOS left it --------------------------------------------------------
  provision = pkgs.writeShellApplication {
    name = "provision-installer-replica";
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
      acl
      gnused
      coreutils
      findutils
      gnugrep
      util-linux
      systemd
    ];
    text = ''
      exec 3>&1 1>&2 # the listing goes to stdout (fd 3), everything else to stderr
      udevadm settle
      part() { # <by-id> <p1 label>: p1 like UGOS's 15 GiB "UGREEN-PRO" (here 8 MiB), p2 the rest
        sgdisk --zap-all "$1"
        sgdisk -n1:2048:+8M -c1:"$2" -t1:8300 -n2:0:0 -c2:primary -t2:fd00 "$1"
      }
      for d in ${lib.escapeShellArgs (map byid (hddIds ++ [ (facts.nvmeId facts.dataNvme) ]))}; do
        part "$d" UGREEN-PRO
      done
      # The system disk like UGOS's, in small: ESP, ext4, swap, ext4 with data; the rest empty.
      sys=${byid (facts.nvmeId facts.systemNvme)}
      sgdisk --zap-all "$sys"
      sgdisk -n1:2048:+8M -c1:kernel -t1:ef00 -n2:0:+16M -c2:rootfs -t2:8300 \
        -n3:0:+4M -c3:swap -t3:8200 -n4:0:+32M -c4:USER-DATA -t4:8300 "$sys"
      usb=${byid (facts.ataId facts.usbDisk)}
      sgdisk --zap-all "$usb"
      sgdisk -n1:2048:0 -c1:primary "$usb"
      udevadm settle
      # The mount names its type: mount's own detection sometimes found nothing on the fresh ext4
      # ("wrong fs type", no kernel message at all). Under udev's lock of the disk, so that its
      # re-read of the partition table (udev watches the disk) cannot come in between.
      # shellcheck disable=SC2016 # $1 is the inner shell's
      udevadm lock --device="$(readlink -f "$sys")" -- bash -euc '
        mkfs.vfat -n kernel "$1-part1"
        mkfs.ext4 -q -L rootfs "$1-part2"
        mkswap -L swap "$1-part3"
        mkfs.ext4 -q -L USER-DATA "$1-part4"
        mkdir -p /mnt/sys
        mount -t ext4 "$1-part4" /mnt/sys || {
          blkid -p "$1-part4"
          exit 1
        }
        head -c 1M /dev/urandom >/mnt/sys/random.bin
        umount /mnt/sys
      ' _ "$sys"
      udevadm settle

      mdadm --create /dev/md1 --run --metadata=1.2 --level=5 --raid-devices=4 --chunk=64 \
        --layout=left-symmetric --bitmap=internal --uuid=${facts.md1.uuid} \
        --homehost=NAS --name=UGREEN-DATA-x86_64-53AA08 ${lib.escapeShellArgs md1Members}
      mdadm --create /dev/md2 --run --metadata=1.2 --level=1 --raid-devices=1 --force \
        --uuid=${facts.md2.uuid} --homehost=NAS --name=UGREEN-DATA-x86_64-53AA08 ${lib.escapeShellArgs md2Members}
      mdadm --wait /dev/md1 /dev/md2 || true
      for p in 1 2; do
        case $p in
        1) vg=${facts.pool1.vg} lv=${facts.pool1.lv} label=${facts.pool1.label} uuid=${facts.pool1.fsUuid} ;;
        2) vg=${facts.pool2.vg} lv=${facts.pool2.lv} label=${facts.pool2.label} uuid=${facts.pool2.fsUuid} ;;
        esac
        pvcreate -y "/dev/md$p"
        vgcreate "$vg" "/dev/md$p"
        lvcreate -y -l 100%FREE -n "$lv" "$vg"
        udevadm settle
        mkfs.btrfs -q -f -L "$label" -U "$uuid" -O ^block-group-tree "/dev/mapper/$vg-$lv"
      done
      mkdir -p /volume1 /volume2 /mnt/usb
      mount ${lv facts.pool1} /volume1
      mount ${lv facts.pool2} /volume2

      cd /volume1
      for s in Media Projects Resources Paperless Archive Games @snapshot @home @home/jonaa @home/ingo; do
        btrfs -q subvolume create "$s"
      done
      # Media: the libraries are jonaa:admin but mode 000 (UGACL granted access); Photos is
      # Immich's (root inside), Anime has root-owned series (in the normalization list).
      mkdir -p Media/Photos/library/admin/2026/10 "Media/Shows/Show A/Season 01" "Media/Anime/Series B" Media/Movies
      for i in $(seq 25); do head -c $((4096 + i * 1531)) /dev/urandom >"Media/Photos/library/admin/2026/10/IMG_$i.jpg"; done
      echo ep >"Media/Shows/Show A/Season 01/ep1.mkv"
      chown -R 1000:10 "Media/Shows/Show A"
      mkdir "Media/Shows/Show A/Season 01/ep1.trickplay" # Jellyfin's, root-owned, left alone
      echo ep >"Media/Anime/Series B/ep1.mkv"
      echo film >Media/Movies/film.mkv
      chown 1000:10 Media/Movies/film.mkv
      # Paperless: app-managed media/export (root, excluded), consume and #recycle root's.
      mkdir -p Paperless/media/documents/originals Paperless/export Paperless/consume "Paperless/#recycle/old"
      for i in $(seq 15); do head -c $((8192 + i * 977)) /dev/urandom >"Paperless/media/documents/originals/$(printf %07d "$i").pdf"; done
      head -c 5000 /dev/urandom >"Paperless/media/documents/originals/weird [1].pdf" # glob-unsafe: never sampled
      echo old >"Paperless/#recycle/old/scan.pdf"
      # Archive: plain data, a read-only archive (left alone), the bin root's.
      mkdir -p Archive/stuff Archive/personal-media/2019 "Archive/#recycle/sub"
      head -c 70000 /dev/urandom >Archive/stuff/blob
      echo p >Archive/personal-media/2019/photo.jpg
      chown -R 1000:10 Archive/stuff Archive/personal-media
      chmod 555 Archive/personal-media/2019
      echo old >"Archive/#recycle/sub/old.txt"
      mkdir -p Projects/demo Games/Saves Resources/fonts "Projects/#recycle" "Games/#recycle" "Resources/#recycle"
      chown -R 1000:10 Projects/demo Games/Saves Resources/fonts
      # jonaa's home: what UGOS's Samba wrote as uid 0, the user units that would shadow
      # NixOS's, a timer stamp that would catch up, mode-000 node_modules, a 0200 dir.
      h=@home/jonaa
      mkdir -p "$h/notes" "$h/.ssh" "$h/.cache"
      for i in $(seq 10); do head -c $((2048 + i * 101)) /dev/urandom >"$h/notes/note-$i.txt"; done
      chown -R 1000:10 "$h"
      chmod 0770 "$h"
      chmod 0700 "$h/.ssh"
      mkdir -p "$h/documents/tax" "$h/projects/agent-bridge/node_modules/pkg" "$h/projects/of-dl/run/a" \
        "$h/projects/demo-ro" "$h/scripts" "$h/firefly" "$h/#recycle/sub" "$h/.config/systemd/user/default.target.wants" \
        "$h/.local/share/systemd/timers"
      echo doc >"$h/documents/tax/2025.pdf"
      chmod 0700 "$h/documents" "$h/documents/tax" "$h/projects" "$h/scripts"
      chmod 0600 "$h/documents/tax/2025.pdf"
      echo 'module.exports = 1' >"$h/projects/agent-bridge/node_modules/pkg/index.js"
      chmod 000 "$h/projects/agent-bridge/node_modules/pkg/index.js" "$h/projects/of-dl/run/a"
      echo code >"$h/projects/code.txt"
      chmod 0600 "$h/projects/code.txt"
      chown 1000:10 "$h/projects/demo-ro"
      chmod 0200 "$h/projects/demo-ro"
      echo 'echo hi' >"$h/scripts/s.sh"
      printf '[Service]\nExecStart=/usr/bin/true\n' >"$h/.config/systemd/user/atlas-sync.service"
      ln -s ../atlas-sync.service "$h/.config/systemd/user/default.target.wants/atlas-sync.service"
      chmod 0700 "$h/.config/systemd/user"
      chown 1000:10 "$h/.config"
      echo stamp >"$h/.local/share/systemd/timers/stamp-security-watch.timer"
      chown -R 1000:10 "$h/.local"
      echo old >"$h/#recycle/sub/old.txt"
      chmod 0777 "$h/#recycle" "$h/#recycle/sub"
      chown 1001:10 @home/ingo
      chmod 0770 @home/ingo
      mkdir -m 0777 "@home/ingo/#recycle"
      echo ingo >@home/ingo/notes.txt
      chown 1001:100 @home/ingo/notes.txt
      # A file of ingo's in a share root: nothing may touch it.
      echo ingo >Media/ingo-file.txt
      chown 1001:100 Media/ingo-file.txt
      chmod 0640 Media/ingo-file.txt
      find Media Paperless Archive Projects Games Resources @home -mindepth 1 -exec touch -h -d '2026-10-01 10:00:00' {} +
      mkdir -p @snapshot/share_folder/Archive @snapshot/home_folder/jonaa
      btrfs -q subvolume snapshot -r Archive @snapshot/share_folder/Archive/2026-10-31
      btrfs -q subvolume snapshot -r @home/jonaa @snapshot/home_folder/jonaa/2026-10-31
      # The libraries and share roots as the stock kernel reads them after the flag clear.
      chown 1000:10 Media/Photos Media/Shows Media/Anime Media/Movies
      chmod 000 Media/Photos Media/Shows Media/Anime Media/Movies
      for s in ${lib.escapeShellArgs facts.pool1.shareRoots}; do
        chown 0:0 "$s"
        chmod 0770 "$s"
      done
      setfattr -n user.installer.ugacl_stand_in -v inert Media

      cd /volume2
      btrfs -q subvolume create Unsorted
      btrfs -q subvolume create @nix
      btrfs -q subvolume snapshot -r Unsorted @Unsorted-2026-10-31
      echo loose >Unsorted/loose.txt
      chown 0:0 Unsorted
      chmod 0770 Unsorted
      mkdir -p docker/restic docker/immich docker/teststack @docker/containers @docker/image @docker/network
      printf '%s\n' ${password} >docker/restic/backup.key
      chmod 600 docker/restic/backup.key
      printf 'RESTIC_REPO_SUBDIR=restic\nRESTIC_USB_LABEL=${facts.usbLabel}\n' >docker/restic/restic.env
      head -c 30000 /dev/urandom >docker/immich/state
      for v in /volume1 /volume2; do
        btrfs quota enable "$v"
        btrfs quota rescan -w "$v"
      done

      mkfs.btrfs -q -f -L ${facts.usbLabel} "$usb-part1"
      mount "$usb-part1" /mnt/usb
      export RESTIC_REPOSITORY=/mnt/usb/restic RESTIC_PASSWORD_FILE=/volume2/docker/restic/backup.key RESTIC_CACHE_DIR=/tmp/restic-cache
      restic init
      restic backup --tag scheduled /volume1/@home/jonaa /volume1/Media/Photos /volume1/Paperless /volume2/docker
      # Changed after the snapshot: step 03 must skip these, not report them as corruption.
      echo changed >>/volume1/Media/Photos/library/admin/2026/10/IMG_1.jpg
      echo changed >>/volume1/@home/jonaa/notes/note-1.txt

      # Owner, mode and type of every entry on both pools, and every entry with a POSIX ACL: the
      # rollbacks must bring this back.
      cd /
      {
        (cd /volume1 && find . -printf '1 %U:%G %m %y %P\n' && getfacl -R -s -p . | sed -n 's/^# file: /1 acl - - /p')
        (cd /volume2 && find . -printf '2 %U:%G %m %y %P\n' && getfacl -R -s -p . | sed -n 's/^# file: /2 acl - - /p')
      } | LC_ALL=C sort >&3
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

  # The same listing, back on UGOS: through RAM snapshots of the LVs whose UGACL bit is cleared
  # on the snapshot only (the stand-in has no UGOS kernel to mount the pools natively).
  listing = pkgs.writeShellApplication {
    name = "replica-listing";
    runtimeInputs = with pkgs; [
      lvm2
      ugreen-btrfs-progs
      util-linux
      coreutils
      findutils
      systemd
      acl
      gnused
    ];
    text = ''
      exec 3>&1 1>&2
      vgchange -ay ${facts.pool1.vg} ${facts.pool2.vg}
      udevadm settle
      n=0
      for p in ${lv facts.pool1} ${lv facts.pool2}; do
        n=$((n + 1))
        cow=/tmp/replica-cow$n
        truncate -s 256M "$cow"
        loop=$(losetup -f --show "$cow")
        dmsetup create "replica-ov$n" --table "0 $(blockdev --getsz "$p") snapshot $p $loop N 8"
        ugreen-btrfstune --ugacl 0 "/dev/mapper/replica-ov$n"
        mkdir -p "/mnt/replica$n"
        mount -o ro,rescue=nologreplay "/dev/mapper/replica-ov$n" "/mnt/replica$n"
      done
      {
        (cd /mnt/replica1 && find . -printf '1 %U:%G %m %y %P\n' && getfacl -R -s -p . | sed -n 's/^# file: /1 acl - - /p')
        (cd /mnt/replica2 && find . -printf '2 %U:%G %m %y %P\n' && getfacl -R -s -p . | sed -n 's/^# file: /2 acl - - /p')
      } | LC_ALL=C sort >&3
      for n in 1 2; do
        umount "/mnt/replica$n"
        dmsetup remove "replica-ov$n"
      done
      losetup -D
      rm -f /tmp/replica-cow1 /tmp/replica-cow2
      vgchange -an ${facts.pool1.vg} ${facts.pool2.vg}
    '';
  };

  # Thermal sensors for the guard (the VM has none), and an it87 hwmon for the fan boost.
  fakeSensors = pkgs.writeShellApplication {
    name = "installer-test-fake-sensors";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      hdd=''${1:?HDD temperature in °C}
      root=/run/installer-test-hwmon
      i=0
      for id in ${lib.escapeShellArgs hddIds}; do
        d=$(basename "$(readlink -f /dev/disk/by-id/"$id")")
        mkdir -p "$root/hwmon$i/device/block/$d"
        echo drivetemp >"$root/hwmon$i/name"
        echo $((hdd * 1000)) >"$root/hwmon$i/temp1_input"
        i=$((i + 1))
      done
      mkdir -p "$root/hwmon$i/device" "$root/hwmon$((i + 1))" "$root/it87"
      echo nvme >"$root/hwmon$i/name"
      echo '${facts.systemNvme.serial}  ' >"$root/hwmon$i/device/serial"
      echo 41000 >"$root/hwmon$i/temp1_input"
      echo coretemp >"$root/hwmon$((i + 1))/name"
      echo "Package id 0" >"$root/hwmon$((i + 1))/temp1_label"
      echo 45000 >"$root/hwmon$((i + 1))/temp1_input"
      for n in 2 3 4; do
        [ -e "$root/it87/pwm$n" ] || { echo 127 >"$root/it87/pwm$n"; echo 1 >"$root/it87/pwm''${n}_enable"; }
      done
    '';
  };

  verifyImage = pkgs.runCommand "installer-verify-image" { } ''
    install -Dm755 ${../dryrun/verify-image.sh} $out/bin/verify-image
    patchShebangs $out/bin
  '';

  vmBase = {
    cores = 2;
    vlans = [ ];
    diskImage = null; # tmpfs root: the replica disks are the only block devices
    qemu.networkingOptions = lib.mkForce [ ];
  };
in
pkgs.testers.runNixOSTest {
  name = "nas-installer";

  nodes.nas =
    { pkgs, ... }:
    {
      virtualisation = vmBase // {
        memorySize = 5120;
        qemu.options = nasQemu;
        # Direct boot through OVMF: UGOS boots by UEFI, and the kexec hands EFI on.
        useEFIBoot = true;
        efi.OVMF = pkgs.OVMF;
      };
      boot.swraid.enable = false; # the test assembles the arrays by hand, as UGOS would run them
      systemd.settings.Manager.RuntimeWatchdogSec = "20min";
      environment.systemPackages = [
        provision
        listing
        pkgs.mdadm
        pkgs.btrfs-progs
        pkgs.efibootmgr
        pkgs.openssh
        ugreen-btrfs-progs
      ];
      # UGOS's identity, which the launcher hands to the installer.
      environment.etc = lib.listToAttrs (
        lib.concatMap (t: [
          (lib.nameValuePair "ssh/ssh_host_${t}_key" {
            source = "${identity}/ssh_host_${t}_key";
            mode = "0600";
          })
          (lib.nameValuePair "ssh/ssh_host_${t}_key.pub" {
            source = "${identity}/ssh_host_${t}_key.pub";
            mode = "0644";
          })
        ]) [ "ed25519" "ecdsa" "rsa" ]
        ++ [
          (lib.nameValuePair "samba/smbpasswd" {
            source = "${identity}/smbpasswd";
            mode = "0600";
          })
        ]
      );
    };

  nodes.installer =
    { config, lib, ... }:
    {
      imports = [ ./default.nix ];
      _module.args.inputs = inputs;
      virtualisation = vmBase // {
        memorySize = 5120;
        fileSystems = lib.mkForce { };
        mountHostNixStore = false;
        directBoot.initrd = "${config.system.build.netbootRamdisk}/initrd";
      };
      hardware.firmware = lib.mkForce [ ]; # no iGPU in the VM
      environment.systemPackages = [ fakeSensors ];
      nasInstaller = {
        target = testTarget;
        hostKeysFile = "${identity}/hostkeys.expected";
        sopsRecipientFile = "${identity}/nas-recipient";
      };
      nasKexec = {
        watchdogModule = "i6300esb";
        facts = {
          DR_WATCHDOG_IDENTITY = "i6300ESB timer";
          DR_SYSTEM_DISK_BYTES = toString sysBytes;
          DR_HWMON_ROOT = "/run/installer-test-hwmon";
          DR_FAN_HWMON_GLOB = "/run/installer-test-hwmon/it87";
          DR_THERMAL_INTERVAL = "3";
          DR_COW_MEMBER = "64M";
          DR_COW_TMPFS = "512M";
        };
      };
    };

  nodes.surface =
    { pkgs, lib, ... }:
    {
      virtualisation.vlans = [ 1 ];
      virtualisation.memorySize = 1536;
      virtualisation.additionalPaths = [ target ];
      networking.interfaces.eth1.ipv4.addresses = lib.mkForce [
        {
          address = "192.168.178.165";
          prefixLength = 24;
        }
      ];
      networking.firewall.enable = false;
      nix.settings.experimental-features = [ "nix-command" ];
      environment.systemPackages = with pkgs; [
        age
        zstd
        gptfdisk
        util-linux
        e2fsprogs
        dosfstools
        jq
        openssh
        verifyImage
      ];
    };

  nodes.installed =
    { pkgs, lib, ... }:
    {
      virtualisation = vmBase // {
        memorySize = 3072;
        qemu.options = installedQemu;
        # Boots from the disks through OVMF: systemd-boot on the system NVMe's new ESP.
        useEFIBoot = true;
        useBootLoader = false;
        directBoot.enable = false;
        mountHostNixStore = false;
        efi.OVMF = pkgs.OVMF;
      };
    };

  testScript =
    { nodes, ... }:
    let
      tree = nodes.installer.system.build.installerTree;
      assemble =
        n: members:
        "mdadm --assemble /dev/md${toString n} --uuid=${facts."md${toString n}".uuid} ${lib.escapeShellArgs members}";
      ssh = "ssh -o BatchMode=yes -o StrictHostKeyChecking=yes root@192.168.178.161";
    in
    ''
      import hashlib
      import os
      import pathlib

      ID = "${identity}"
      TREE = "${tree}"
      TARGET = "${target}"
      SSH = "${ssh}"
      SYS = "${byid (facts.nvmeId facts.systemNvme)}"
      SYS_ID = "${facts.nvmeId facts.systemNvme}"
      LV1 = "${lv facts.pool1}"
      LV2 = "${lv facts.pool2}"

      disk_dir = pathlib.Path(nas.state_dir).parent / "installer-disks"
      disk_dir.mkdir(exist_ok=True)
      os.environ["INSTALLER_DISK_DIR"] = str(disk_dir)
      for name, mib in [${lib.concatMapStringsSep ", " (d: ''("${d.name}", ${toString d.mib})'') disks}]:
          with open(disk_dir / f"{name}.img", "wb") as f:
              f.truncate(mib << 20)


      def sha(path, start=0, end=None):
          h = hashlib.sha256()
          with open(path, "rb") as f:
              f.seek(start)
              left = (end if end is not None else os.path.getsize(path)) - start
              while left > 0:
                  chunk = f.read(min(1 << 20, left))
                  if not chunk:
                      break
                  h.update(chunk)
                  left -= len(chunk)
          return h.hexdigest()


      def gpt_part(path, number):
          """(first, last) LBA of partition <number> from the primary GPT."""
          with open(path, "rb") as f:
              f.seek(512)
              hdr = f.read(92)
              assert hdr[:8] == b"EFI PART", path
              lba, n, size = (int.from_bytes(hdr[a:b], "little") for a, b in ((72, 80), (80, 84), (84, 88)))
              f.seek(lba * 512 + (number - 1) * size)
              e = f.read(size)
          return int.from_bytes(e[32:40], "little"), int.from_bytes(e[40:48], "little")


      def outside_md(name):
          """Hash of everything on a data disk except its md member partition (p2)."""
          path = disk_dir / f"{name}.img"
          first, last = gpt_part(path, 2)
          return sha(path, 0, first * 512) + sha(path, (last + 1) * 512)


      DATA = ["hdd1", "hdd2", "hdd3", "hdd4", "nvdata"]


      def check_disks(when, system_disk_original=True, usb=True):
          for d in DATA:
              assert outside_md(d) == OUTSIDE0[d], f"{when}: {d} changed outside its md member partition"
          if usb:
              assert sha(disk_dir / "usb.img") == FULL0["usb.img"], f"{when}: the USB backup disk changed"
          if system_disk_original:
              assert sha(disk_dir / "nvsys.img") == FULL0["nvsys.img"], f"{when}: the system disk is not UGOS's"
          print(f"{when}: disks as expected (outside md, USB{', system disk' if system_disk_original else '''}) ")


      def filtered(listing):
          keep = []
          for line in listing.splitlines():
              pool, _, _, _, path = (line.split(" ", 4) + [""])[:5]
              if pool == "2" and (path == "tmp" or path.startswith("tmp/")):
                  continue  # jonaa's tmp: the installer tree is copied there
              if path == "nixos-migration" or path.startswith("nixos-migration/"):
                  continue  # root's: the records, the state and the tree (pool2), the docker-metadata tar (pool1)
              keep.append(line)
          return keep


      def boot_ugos():
          nas.start()
          nas.wait_for_unit("multi-user.target")
          # UGOS runs both arrays read-write.
          nas.succeed("${assemble 1 md1Members} && ${assemble 2 md2Members}")
          nas.succeed("mdadm --wait /dev/md1 /dev/md2 || true")


      def launch():
          surface_pub = pathlib.Path(ID + "/surface_root.pub").read_text().strip()
          nas.succeed("rm -rf /root/installer && cp -r " + TREE + " /root/installer")
          out = nas.succeed("/root/installer/launch-installer-from-ugos.sh --check 2>&1")
          assert "packing the host keys" in out and "--check: all checks passed" in out, out
          nas.succeed("! ls /dev/shm | grep -q nas-installer-secrets")  # deleted after the load
          nas.execute("/root/installer/launch-installer-from-ugos.sh --yes >&2 &", check_return=False)
          nas.connected = False
          nas.connect()
          nas.wait_for_unit("multi-user.target")
          nas.succeed('[ "$(hostname)" = nas-installer ]')
          # surface's key (in reality the CA certificate or the key baked into the image)
          nas.succeed(f"install -d -m 700 /root/.ssh && echo '{surface_pub}' > /root/.ssh/authorized_keys && chmod 600 /root/.ssh/authorized_keys")
          nas.succeed("touch /run/installer-alive")
          nas.succeed("installer-test-fake-sensors 35")
          nas.wait_until_succeeds("grep -q '^hdd ' /run/installer/thermal.status", timeout=60)
          surface.wait_until_succeeds(SSH + " true", timeout=120)


      def ok(cmd):
          nas.succeed(cmd + " >&2")


      def image_on_surface():
          surface.succeed(
              SSH + " installer-01-image-system-disk stream --recipient $(cat " + ID + "/jona-recipient) > /root/img.age"
          )
          surface.succeed(SSH + " cat /run/installer/01-system-disk.sha256 > /root/img.sha256")
          out = surface.succeed("verify-image -i " + ID + "/jona.key --hashes /root/img.sha256 /root/img.age")
          assert "RESULT: PASS" in out, out
          # 05's --image-verified: the hash only a passing verify-image prints.
          verified = [line.split()[-1] for line in out.splitlines() if line.startswith("VERIFIED raw sha256 ")]
          assert len(verified) == 1 and verified[0] == surface.succeed("awk '$2 == \"raw\" {print $1}' /root/img.sha256").strip(), out
          return verified[0]


      def to_03():
          ok("installer-00-preflight")
          raw = image_on_surface()
          # 02 refuses without its confirmation; 03 too.
          nas.fail("installer-02-assemble </dev/null")
          ok("installer-02-assemble --yes")
          ok("installer-03-clear-flags --yes")
          return raw


      def copy_tree():
          # As on the box, where jonaa copies the tree to /volume2/tmp: 05 takes the rescue kernel
          # and initrd from it (and keeps it out of /volume2/tmp).
          surface.succeed(
              SSH + " install -d /volume2/tmp/nixos-migration/installer && cd " + TREE
              + " && tar -chf - bzImage initrd cmdline SHA256SUMS | " + SSH + " tar -C /volume2/tmp/nixos-migration/installer -xf -"
          )


      with subtest("provision the replica on the UGOS stand-in"):
          nas.start()
          nas.wait_for_unit("multi-user.target")
          LISTING0 = filtered(nas.succeed("provision-installer-replica"))
          assert len(LISTING0) > 80, LISTING0
          nas.shutdown()
      FULL0 = {p.name: sha(p) for p in sorted(disk_dir.glob("*.img"))}
      OUTSIDE0 = {d: outside_md(d) for d in DATA}

      surface.start()
      surface.wait_for_unit("multi-user.target")
      surface.succeed(
          "install -d -m 0700 /root/.ssh && install -m 0600 " + ID + "/surface_root /root/.ssh/id_ed25519"
          " && echo \"192.168.178.161 $(cat " + ID + "/ssh_host_ed25519_key.pub)\" > /root/.ssh/known_hosts"
      )

      # ---------------- cycle 1: up to 04, then back to UGOS before 05 ----------------
      with subtest("cycle 1: the launcher hands over the host keys; 00 checks them, EFI and the self-test"):
          boot_ugos()
          launch()
          ok("installer-00-preflight")
          txt = nas.succeed("cat /run/installer/00-preflight.log")
          for want in ["ed25519 key is the NAS's", "sshd uses it", "derives the sops recipient",
                       "decrypts the NAS's secrets", "smbpasswd from UGOS: 2 accounts", "EFI variables are available",
                       "kernel refuses writes to a read-only partition (EPERM)"]:
              assert want in txt, want
          nas.succeed("test ! -e /nas-cutover-secrets && test \"$(stat -c %a /run/installer/secrets)\" = 700")

      with subtest("cycle 1: 01 image pulled by surface and verified there; 02 assembles read-write, only md members written"):
          raw1 = image_on_surface()
          nas.fail("installer-02-assemble </dev/null")
          ok("installer-run 02 --yes")  # detached, its log followed
          txt = nas.succeed("cat /run/installer/02-assemble.log")
          assert "writes reached only allowlisted devices" in txt, txt
          # Before anything was writable: every member disk's GPT backed up, every superblock copy
          # recorded (the replica's LVs are too small for the copy at 256 GiB).
          assert nas.succeed("ls /run/installer/02-gpt-*.sgdisk | wc -l").strip() == "5"
          sb = nas.succeed("cat /run/installer/02-superblock-copies.txt").splitlines()
          assert sorted(l.split()[0] + " " + l.split()[1] for l in sb) == ["pool1 65536", "pool1 67108864", "pool2 65536", "pool2 67108864"], sb
          assert all(l.split(" ", 3)[2:] == ["${facts.incompatUgacl}", "${facts.ugaclTail}"] for l in sb), sb
          nas.succeed("installer-wait 02 10")  # done: PASS at once
          # Only the five member partitions (and with them their disks) are writable.
          allow = nas.succeed("awk '{print $1, $4}' /run/installer/rw-allow")
          assert sorted(allow.split()) == sorted(sum([["part", m] for m in ${builtins.toJSON facts.md1.members} + ${builtins.toJSON facts.md2.members}], [])), allow
          for p in ["${byid "${builtins.head hddIds}-part1"}", SYS, "${byid (facts.ataId facts.usbDisk)}"]:
              out = nas.fail(f"dd if=/dev/zero of={p} bs=4096 count=1 oflag=direct conv=notrunc 2>&1")
              assert "Operation not permitted" in out, out
          # udev's change events must not take the members' write access away again.
          nas.succeed("udevadm trigger --action=change --subsystem-match=block && udevadm settle")
          nas.succeed("test \"$(blockdev --getro ${builtins.head md1Members})\" = 0")
          nas.succeed("test \"$(blockdev --getro ${byid "${builtins.head hddIds}-part1"})\" = 1")

      with subtest("cycle 1: 03 clears the bit (pool2 first), mounts, restic matches, quotas off, the image is held"):
          ok("installer-03-clear-flags --yes")
          for lvdev in [LV1, LV2]:
              nas.succeed(f"btrfs inspect-internal dump-super {lvdev} | grep -q '^incompat_flags.*0x361$'")
          txt = nas.succeed("cat /run/installer/03-clear-flags.log")
          assert "superblock copies read ${facts.incompatUgacl}, '${facts.ugaclTail}' (as UGOS left it)" in txt, txt
          assert "superblock copies read 0x361, '${facts.stockTail}' (after --ugacl 0)" in txt, txt
          # An unplanned reset from here on stops in the firmware setup.
          nas.succeed("installer-status | grep 'ARMED: the next reset' >&2")  # all of it: grep -q would close the pipe early
          assert txt.index("pool2 incompat_flags 0x361") < txt.index("pool1: ugreen-btrfstune"), "pool1 was cleared before pool2 was checked"
          assert "sampled files match the restic snapshot byte for byte" in txt, txt
          assert "pool1: quotas off" in txt and "pool2: quotas off" in txt, txt
          nas.succeed("test -e /run/installer/hold.d/pools-modified")
          nas.succeed("findmnt -n -o OPTIONS /home | grep -q '^rw,'")
          # Held: no dead-man reboot, and heat raises the fans instead of rebooting.
          nas.succeed("rm /run/installer-alive && systemctl start installer-deadman-alive && touch /run/installer-alive")
          nas.succeed("systemctl start installer-deadman-cap")
          nas.succeed("journalctl -u installer-deadman-cap | grep -q 'held (no reboot)'")
          nas.succeed("installer-test-fake-sensors 55")
          nas.wait_until_succeeds("journalctl -u installer-thermal-guard | grep -q 'NOT rebooting; fans at full speed'", timeout=60)
          nas.succeed("for n in 2 3 4; do grep -qx 255 /run/installer-test-hwmon/it87/pwm$n; done")
          nas.succeed("installer-test-fake-sensors 35")
          nas.succeed("systemctl is-active multi-user.target")

      with subtest("cycle 1: 04 with the NAS config's lists: roots, libraries, ownership, modes, guards"):
          ok("installer-run 04")
          txt = nas.succeed("cat /run/installer/04-prepare-pools.log")
          nas.succeed("getfacl -p /volume1/Paperless/consume | grep -qx group:admin:rwx")
          nas.succeed("getfacl -p /volume1/Paperless/consume | grep -qx default:group:admin:rwx")
          for share in ["Archive", "Games", "Media", "Paperless", "Projects", "Resources", "Unsorted", "personal_folder"]:
              assert f"nas-smb-guard accepts {share}" in txt, share
          assert "refuses" not in txt, txt
          # Photos: jonaa:admin 0770 here; with immich.nix imported it is immich:admin 0750 (not checked)
          for p in ["/volume1/Media", "/volume1/Media/Shows"${lib.optionalString (!testTarget.config.services.immich.enable) ", \"/volume1/Media/Photos\""}, "/volume2/Unsorted"]:
              nas.succeed(f"test \"$(stat -c '%a %U:%G' {p})\" = '770 jonaa:admin'")
          nas.succeed("setpriv --reuid=1000 --regid=10 --groups=10,100,133,1000 ls '/volume1/Media/Shows/Show A' >&2")
          nas.succeed("test \"$(stat -c %U '/volume1/Media/Anime/Series B')\" = jonaa")  # normalized
          nas.succeed("test \"$(stat -c %U '/volume1/Media/Shows/Show A/Season 01/ep1.trickplay')\" = root")  # not in the list
          nas.succeed("test \"$(stat -c %U /volume1/Paperless/media/documents/originals/0000001.pdf)\" = root")  # excluded
          nas.succeed("test \"$(stat -c '%U %a' '/home/ingo/#recycle')\" = 'ingo 777'")
          nas.succeed("test \"$(stat -c '%a' /home/jonaa/projects/agent-bridge/node_modules/pkg/index.js)\" = 600")
          nas.succeed("test \"$(stat -c '%a' /home/jonaa/projects/demo-ro)\" = 700")
          nas.succeed("test -d /home/jonaa/.config/systemd/user.ugos && test ! -e /home/jonaa/.config/systemd/user")
          nas.succeed("test -d /home/jonaa/.local/share/systemd/timers.ugos && test ! -e /home/jonaa/.local/share/systemd/timers")
          nas.succeed("ls /volume1/nixos-migration/docker-meta-*.tar")
          nas.succeed("ls /volume2/nixos-migration/ownership-before-*.txt /volume2/nixos-migration/modes-before-*.txt")
          nas.succeed("test \"$(stat -c '%a %U' /volume2/nixos-migration /volume1/nixos-migration | sort -u)\" = '700 root'")
          nas.succeed("test \"$(stat -c '%a' /volume1/Archive/personal-media/2019)\" = 555")  # left alone

      with subtest("cycle 1: 05 --check holds every guard without writing; the rollback before 05"):
          nas.fail("installer-05-install --system /nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-other --check >&2")
          nas.succeed("installer-05-install --check >&2 || true")  # the closure is not there yet: a FAIL, no write
          nas.succeed("! grep -q '^disk ' /run/installer/rw-allow")
          ok("installer-run rollback --confirm rollback")
          nas.succeed("test ! -e /run/installer/hold.d/pools-modified")
          nas.succeed("installer-status | grep '   not armed' >&2")
          assert "every superblock copy is as before the cutover" in nas.succeed("cat /run/installer/rollback-to-ugos.log")
          for lvdev in [LV1, LV2]:
              nas.fail(f"test -e {lvdev}")
          nas.execute("systemctl reboot >&2 &", check_return=False)
          nas.wait_for_shutdown()
          check_disks("after the rollback before 05")

      with subtest("cycle 1: UGOS's pools are as provisioned: the UGACL bit, every owner and mode"):
          boot_ugos()
          nas.succeed("vgchange -ay ${facts.pool1.vg} ${facts.pool2.vg} && udevadm settle")
          for lvdev in [LV1, LV2]:
              nas.succeed(f"btrfs inspect-internal dump-super {lvdev} | grep -q '^incompat_flags.*${facts.incompatUgacl}$'")
          now = filtered(nas.succeed("replica-listing"))
          diff = sorted(set(now) ^ set(LISTING0))
          assert not diff, "owner/mode listing differs after the rollback:\n" + "\n".join(diff[:40])

      # ---------------- cycle 2: up to 05, then back to UGOS with the image ----------------
      with subtest("cycle 2: 00-04 again (the records of cycle 1 were moved aside), the tree and the closure from surface, 05"):
          launch()
          raw2 = to_03()
          ok("installer-04-prepare-pools")
          copy_tree()
          surface.succeed("NIX_SSHOPTS='-o BatchMode=yes -o StrictHostKeyChecking=yes' nix copy --no-check-sigs --to ssh-ng://root@192.168.178.161 " + TARGET)
          ok("installer-05-install --check")
          txt = nas.succeed("cat /run/installer/05-install.log")
          for want in ["EFI variables take writes", "rescue installer: /volume2/tmp/nixos-migration/installer is this build",
                       "the disko script mentions no other device", "every path of the closure verifies"]:
              assert want in txt, want
          assert raw2 not in txt, "05 --check printed the raw hash: the gate would not prove verify-image passed"
          nas.fail("installer-05-install --image-verified " + raw2 + " --confirm-wipe nvme-wrong >&2")
          nas.fail("installer-05-install --image-verified " + "0" * 64 + " --confirm-wipe " + SYS_ID + " >&2")
          ok("installer-05-install --image-verified " + raw2 + " --confirm-wipe " + SYS_ID)
          txt = nas.succeed("grep -v '^      | ' /run/installer/05-install.log")  # without nixos-install's output
          for want in ["discarded", "the ESP is freshly formatted", "btrfs label nixos, subvolumes @log @nix @root @swap",
                       "a reset from here on boots it", "survived nixos-install's boot loader install"]:
              assert want in txt, want
          nas.succeed("findmnt -n -o FSTYPE /mnt | grep -qx btrfs && test -s /mnt/etc/ssh/ssh_host_ed25519_key")
          nas.succeed("efibootmgr | grep -q 'Linux Boot Manager'")
          nas.succeed("test -s /mnt/boot/loader/entries/nas-installer-rescue.conf && test -s /mnt/boot/EFI/nas-installer/initrd")
          # The rescue entry is preferred: no more stopping in the firmware setup.
          nas.succeed("installer-status | grep '   not armed' >&2")
          # The tree is root's now, out of /volume2/tmp.
          nas.succeed("test -s /volume2/nixos-migration/installer/initrd && test ! -e /volume2/tmp/nixos-migration/installer")
          # 01 never images a disk 05 has started on (that would replace the way back).
          out = nas.fail("installer-01-image-system-disk stream 2>&1 >/dev/null")
          assert "carries disko's partitions" in out, out

      with subtest("cycle 2: the rollback re-flags the pools, then writes the image back from surface, byte for byte"):
          nas.fail("installer-rollback-to-ugos --confirm rollback </dev/null >&2")  # 05 ran: the image is required
          surface.succeed(
              "age -d -i " + ID + "/jona.key /root/img.age | " + SSH
              + " installer-rollback-to-ugos --restore-system-disk --raw-sha256 " + raw2 + " --confirm rollback >&2"
          )
          txt = nas.succeed("cat /run/installer/rollback-to-ugos.log")
          assert txt.index("the UGACL bit is back") < txt.index("writing the image to"), "the system disk was restored before the pools had their bit"
          assert txt.index("BOOT_TO_FW_UI armed") < txt.index("writing the image to"), "the dd ran without BOOT_TO_FW_UI"
          assert "every superblock copy is as before the cutover" in txt, txt
          nas.succeed("installer-status | grep '   not armed' >&2")
          assert "moved /volume2/nixos-migration/installer back to /volume2/tmp/nixos-migration/installer" in txt, txt
          nas.succeed("test ! -e /run/installer/hold.d/pools-modified")
          nas.succeed("! efibootmgr | grep -q 'Linux Boot Manager'")
          # The order 00 found (what the rollback controls; OVMF itself may add entries at a boot).
          nas.succeed("test \"$(grep ^BootOrder /run/installer/00-efibootmgr.txt)\" = \"$(efibootmgr | grep ^BootOrder)\"")
          # A second run in the same boot needs no image any more: the disk is UGOS's again.
          ok("installer-02-assemble --for-rollback --yes")
          ok("installer-rollback-to-ugos --confirm rollback </dev/null")
          assert "the system disk is UGOS's: no disko partitions" in nas.succeed("cat /run/installer/rollback-to-ugos.log")
          nas.execute("systemctl reboot >&2 &", check_return=False)
          nas.wait_for_shutdown()
          check_disks("after the rollback with the image")

      with subtest("cycle 2: UGOS's pools and boot order are back"):
          boot_ugos()
          nas.succeed("vgchange -ay ${facts.pool1.vg} ${facts.pool2.vg} && udevadm settle")
          for lvdev in [LV1, LV2]:
              nas.succeed(f"btrfs inspect-internal dump-super {lvdev} | grep -q '^incompat_flags.*${facts.incompatUgacl}$'")
          nas.succeed("! efibootmgr | grep -q 'Linux Boot Manager'")
          now = filtered(nas.succeed("replica-listing"))
          diff = sorted(set(now) ^ set(LISTING0))
          assert not diff, "owner/mode listing differs after the second rollback:\n" + "\n".join(diff[:40])

      # ---------------- cycle 3: the cutover ----------------
      with subtest("cycle 3: 00-06, the rescue entry, the reboot"):
          launch()
          raw3 = to_03()
          ok("installer-04-prepare-pools")
          copy_tree()  # over the copy cycle 2's rollback moved back
          surface.succeed("NIX_SSHOPTS='-o BatchMode=yes -o StrictHostKeyChecking=yes' nix copy --no-check-sigs --to ssh-ng://root@192.168.178.161 " + TARGET)
          ok("installer-05-install --image-verified " + raw3 + " --confirm-wipe " + SYS_ID)
          nas.succeed("installer-run 06 --no-reboot >&2")
          nas.succeed("installer-status | grep '   not armed' >&2")
          txt = nas.succeed("cat /run/installer/06-verify-reboot.log")
          for want in ["one NixOS boot entry", "its init is the installed system", "fstab: / = /dev/disk/by-partlabel/disk-system-root",
                       "fstab: /volume1 = pool1 by UUID", "fstab: /volume2 = pool2 by UUID", "decrypts the NAS's secrets",
                       "BootOrder starts with", "rescue entry nas-installer-rescue.conf on the ESP", "hashed like the tree's",
                       "preferred boot entry: the rescue installer", "one-shot: nixos-"]:
              assert want in txt, want
          nas.succeed("systemctl reboot >&2 &")
          nas.wait_for_shutdown()
          check_disks("after 06", system_disk_original=False)

      with subtest("the installed system boots by UEFI from the system NVMe and passes the health gate"):
          installed.efi_vars_path = nas.efi_vars_path
          installed.start()
          installed.wait_for_unit("multi-user.target")
          installed.succeed("test \"$(readlink -f /run/booted-system)\" = " + TARGET)
          installed.succeed("bootctl status >&2")
          installed.wait_for_unit("boot-complete.target")
          # A healthy boot leaves the rescue preferred: only a passing nas-cutover-first-boot ends that.
          installed.succeed("test \"$(tail -c +5 ${loaderVar "LoaderEntryPreferred"} | tr -d '\\000')\" = nas-installer-rescue.conf")
          assert installed.succeed("cat /etc/ssh/ssh_host_ed25519_key.pub").split()[:2] == pathlib.Path(ID + "/ssh_host_ed25519_key.pub").read_text().split()[:2]
          installed.succeed("test -s /run/secrets/ha-token")  # sops-nix decrypted with the carried-over key

      with subtest("first boot: pools, Samba with UGOS's passwords, user units, the helper"):
          for mp in ["/volume1", "/home", "/volume2"]:
              installed.succeed(f"mountpoint -q {mp}")
          installed.wait_for_unit("samba-smbd.service")
          installed.succeed("systemctl show -p Result --value nas-cutover-smbpasswd | grep -qx success")
          installed.succeed("test -e /var/lib/nas-cutover/smbpasswd.imported && test ! -e /var/lib/nas-cutover/smbpasswd")
          for share in ["Media", "Paperless", "Archive", "Games", "Projects", "Resources", "Unsorted", "personal_folder"]:
              installed.succeed(f"smbclient //127.0.0.1/{share} -U jonaa%test-only -c ls >&2")
          installed.succeed("smbclient //127.0.0.1/Media -U jonaa%test-only -c 'ls \"Shows/Show A/*\"' | grep -q 'Season 01'")
          installed.succeed("smbclient //127.0.0.1/personal_folder -U ingo%test-only -c ls >&2")
          installed.fail("smbclient //127.0.0.1/Archive -U ingo%test-only -c ls")
          installed.succeed("! journalctl -b -t nas-smb-guard | grep -q refused")
          installed.wait_for_unit("user@1000.service")
          src = installed.succeed("systemctl --user -M jonaa@ show -p FragmentPath --value atlas-sync.service").strip()
          assert src.startswith("/etc/systemd/user/"), src  # not shadowed by UGOS's copy
          installed.wait_until_succeeds("ip -6 addr show dev lan0 scope global | grep -q '${ipv6TestPrefix}::155/'", timeout=60)
          installed.wait_for_unit("docker.service")
          out = installed.succeed("nas-cutover-first-boot --wait 1 2>&1")
          print(out)
          assert "RESULT: PASS" in out, out
          for want in ["Paperless/consume: group admin rwx through the ACL", "wrote and deleted a file in Paperless/consume",
                       "Samba account ingo (from UGOS) is in passdb", "LoaderEntryPreferred no longer names the rescue installer"]:
              assert want in out, want
          installed.succeed("test ! -e ${loaderVar "LoaderEntryPreferred"}")
          installed.wait_until_succeeds("grep -q 'first NixOS boot' /var/lib/fake-ha/requests.jsonl", timeout=60)

      with subtest("rescue: a first boot that never gets healthy falls back to the installer on the ESP"):
          # 05's and 06's variables again: the rescue preferred, NixOS the one-shot.
          nixos_id = installed.succeed(
              "basename /boot/loader/entries/nixos-*.conf | sed -E 's/[+][0-9]+(-[0-9]+)?[.]conf$/.conf/'").strip()
          installed.succeed(r"${preferRescue}")
          installed.succeed("bootctl set-oneshot " + nixos_id)
          installed.shutdown()
          # The console queue still holds the earlier boots' lines: drop them, so that the match
          # below is this boot's kernel (the one-shot entry, used up by systemd-boot by then).
          while not installed.last_lines.empty():
              installed.last_lines.get_nowait()
          installed.start()
          installed.wait_for_console_text("Linux version")
          installed.crash()
          installed.start()
          installed.wait_for_unit("multi-user.target")
          installed.succeed('[ "$(hostname)" = nas-installer ] && grep -qw installer.rescue=1 /proc/cmdline')
          # The way back from here: 00 (no host keys in a rescue boot is fine) and 02 for a rollback.
          installed.succeed("touch /run/installer-alive && installer-test-fake-sensors 35")
          installed.wait_until_succeeds("grep -q '^hdd ' /run/installer/thermal.status", timeout=60)
          installed.succeed("installer-00-preflight >&2")
          installed.succeed("grep -q 'booted as the RESCUE entry' /run/installer/00-preflight.log")
          installed.succeed("installer-02-assemble --for-rollback --yes >&2")
          installed.succeed("test -b " + LV1 + " && test -b " + LV2)
          # Cleared pools and NixOS on the system disk: held, no dead-man reboot from here on.
          installed.succeed("grep -q 'pool2 has no UGACL bit' /run/installer/hold.d/pools-modified")
          installed.succeed("grep -q \"disko's partitions\" /run/installer/hold.d/pools-modified")
          # What a passing nas-cutover-first-boot does: the rescue no longer preferred.
          installed.succeed("chattr -i ${loaderVar "LoaderEntryPreferred"} && rm ${loaderVar "LoaderEntryPreferred"}")
          installed.shutdown()

      with subtest("back in NixOS: --finalize drops the rescue entry"):
          installed.start()
          installed.wait_for_unit("multi-user.target")
          installed.succeed("test \"$(readlink -f /run/booted-system)\" = " + TARGET)
          # The entry was blessed at the first boot: no boot counting now, so nothing pulls in
          # boot-complete.target or the health gate (whose failure would reboot).
          for unit in ["boot-complete.target", "nas-boot-health.service"]:
              installed.succeed(f"test \"$(systemctl show -p ActiveState --value {unit})\" = inactive")
          out = installed.succeed("nas-cutover-first-boot --finalize 2>&1")
          assert "RESULT: PASS" in out, out
          installed.succeed("test ! -e /boot/loader/entries/nas-installer-rescue.conf && test ! -e /boot/EFI/nas-installer")
          installed.shutdown()
          for d in DATA:
              assert outside_md(d) == OUTSIDE0[d], f"{d} changed outside its md member partition"
    '';
}
