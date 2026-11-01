# checks.x86_64-linux.nas-base: users.nix + storage.nix (+ notify.nix) + samba.nix on a
# replica of the NAS disk stack (README.md §Storage stack), through the phase-4 story:
#   1. first boot, no pools: provision the replica with the production ids/names/UUIDs,
#      UGOS-style root:root leftovers and a stray array, then set the UGACL bit
#   2. reboot: md/LVM come up in stage 2, the stock kernel refuses both pools, the box
#      boots, nothing touches or remounts the empty mount points, Jona is told
#   3. clear the bit by hand and mount: share/home roots fixed; reboot: everything up
#   4. recycle guard, ownership normalization, Samba matrix, LAN-only binding, Requisite
#      (an unmounted pool stays unmounted), notifications, btrbk, scrub, md check
#   5. a dead md1 member: md1 starts degraded in stage 2, pool1 mounts, one alert
# The test script itself is ./base.py.
{ pkgs, inputs }:
let
  sshKeys = import (pkgs.path + "/nixos/tests/ssh-keys.nix") pkgs;

  # Runs inside the VM on the first boot. Device names are by-id (virtio serials), the
  # rest (md/LVM/btrfs names, UUIDs, labels, flags) is copied from production.
  provision = pkgs.writeShellScript "provision-nas-replica" ''
    set -euxo pipefail
    udevadm settle

    # Like UGOS: p1 "UGREEN-PRO" without any filesystem, p2 "primary" = md member.
    for disk in hdd1 hdd2 hdd3 hdd4 nvme1; do
      printf 'label: gpt\nsize=32MiB, name="UGREEN-PRO"\nname="primary"\n' \
        | sfdisk --quiet /dev/disk/by-id/virtio-$disk
    done
    printf 'label: gpt\nname="primary"\n' | sfdisk --quiet /dev/disk/by-id/virtio-usb1
    udevadm settle

    # The images are zero-filled, so parity is already consistent: skip the resync.
    mdadm --create /dev/md1 --run --assume-clean --level=5 --raid-devices=4 \
      --metadata=1.2 --chunk=64 --bitmap=internal \
      --uuid=164583b8:e16c884d:005d2c82:91bbdc04 \
      --name=NAS:UGREEN-DATA-x86_64-53AA08 --homehost=NAS \
      /dev/disk/by-id/virtio-hdd{1,2,3,4}-part2
    mdadm --create /dev/md2 --run --force --level=1 --raid-devices=1 --metadata=1.2 \
      --uuid=fb3d12fc:aa3e0f6b:8b45542f:e2c01069 \
      --name=NAS:UGREEN-DATA-x86_64-53AA08 --homehost=NAS \
      /dev/disk/by-id/virtio-nvme1-part2
    # A stray array on another disk, even named as local to this host: AUTO -all must
    # never assemble it (right after the stop below, udev already tries).
    mdadm --create /dev/md9 --run --force --level=1 --raid-devices=1 --metadata=1.2 \
      --uuid=0badc0de:00000000:00000000:00000001 --homehost=nas --name=nas:stray \
      /dev/disk/by-id/virtio-stray1
    mdadm --stop /dev/md9
    udevadm settle

    pvcreate /dev/md1
    vgcreate ug_8EE69B_1764234679_pool1 /dev/md1
    lvcreate --yes -l 100%FREE -n volume1 ug_8EE69B_1764234679_pool1
    pvcreate /dev/md2
    vgcreate ug_8EE69B_1764613608_pool2 /dev/md2
    lvcreate --yes -l 100%FREE -n volume1 ug_8EE69B_1764613608_pool2
    udevadm settle

    # Same feature set as the real pools: stock mkfs >= 7 adds block-group-tree, UGOS didn't.
    mkfs.btrfs -q -O ^block-group-tree -L pool1 -U 61f5bbb2-4833-496b-875c-7758e10f8910 \
      /dev/mapper/ug_8EE69B_1764234679_pool1-volume1
    mkfs.btrfs -q -O ^block-group-tree -L pool2 -U b5b06d4e-7faf-427e-a517-2646c340ce1a \
      /dev/mapper/ug_8EE69B_1764613608_pool2-volume1
    mkfs.btrfs -q -L tier1-backup -U a7b6f2a4-7b44-44f6-bcfd-96b1fe970c1d \
      /dev/disk/by-id/virtio-usb1-part1
    udevadm settle

    mkdir -p /mnt/p1 /mnt/p2 /mnt/usb
    mount -o subvolid=5 /dev/mapper/ug_8EE69B_1764234679_pool1-volume1 /mnt/p1
    mount -o subvolid=5 /dev/mapper/ug_8EE69B_1764613608_pool2-volume1 /mnt/p2
    mount /dev/disk/by-id/virtio-usb1-part1 /mnt/usb

    cd /mnt/p1
    shares="Media Archive Paperless Projects Resources Games"
    for s in $shares; do
      btrfs subvolume create "$s"
      mkdir "$s/sub"
      echo "$s" > "$s/readme.txt"
      echo "$s" > "$s/sub/file.txt"
    done
    btrfs subvolume create @home
    btrfs subvolume create @home/jonaa
    btrfs subvolume create @home/ingo
    mkdir @home/jonaa/sub
    echo jonaa > @home/jonaa/notes.txt
    echo doc > @home/jonaa/sub/doc.txt
    echo ingo > @home/ingo/notes.txt
    # Mostly plain POSIX: jonaa:admin 0770; homes as measured on UGOS.
    chown -R 1000:10 $shares @home/jonaa
    chmod -R 0770 $shares
    chmod 0700 @home/jonaa
    chown -R 1001:10 @home/ingo
    chmod -R 0770 @home/ingo

    # What UGOS's Samba left behind for @admin (`admin users`, i.e. uid 0): root:root trees
    # in the shares and the home, the #recycle trees included.
    mkdir -m 0755 Archive/rootdir
    echo r > Archive/rootdir/file.txt
    mkdir -m 0700 Archive/private
    echo p > Archive/private/secret.txt
    chmod 0600 Archive/private/secret.txt
    mkdir -p -m 0755 "Archive/#recycle/sub"
    echo old > "Archive/#recycle/sub/old.txt"
    mkdir -m 0755 Paperless/consume Paperless/media Paperless/export
    echo pdf > Paperless/media/doc.pdf
    mkdir -m 0755 Media/Photos
    echo jpg > Media/Photos/img.jpg
    mkdir -m 0755 @home/jonaa/projects
    echo code > @home/jonaa/projects/code.txt
    mkdir -p -m 0755 @home/jonaa/.config/systemd/user
    mkdir -p -m 0755 "@home/jonaa/#recycle/sub"
    # A file of ingo's right in a share root: neither the root rules nor the normalization
    # may touch it.
    echo ingo > Media/ingo-file.txt
    chown 1001:100 Media/ingo-file.txt
    chmod 0640 Media/ingo-file.txt

    # UGOS's own snapshot tree, with an old snapshot that must survive untouched.
    btrfs subvolume create @snapshot
    mkdir -p @snapshot/share_folder/Archive
    btrfs subvolume snapshot -r Archive @snapshot/share_folder/Archive/2026-10-31
    # What the flag clear leaves behind: share roots without any permission (UGACL used
    # to grant access). ingo's home root gets the same worst case.
    for s in $shares; do
      chown 0:0 "$s"
      chmod 0000 "$s"
    done
    chown 0:0 @home/ingo
    chmod 0000 @home/ingo

    cd /mnt/p2
    btrfs subvolume create Unsorted
    echo unsorted > Unsorted/file.txt
    mkdir -p docker/stack # a plain directory, not a subvolume, as on the NAS
    echo 'services: {}' > docker/stack/compose.yaml
    chown -R 1000:10 Unsorted docker
    chmod -R 0770 Unsorted
    chown 0:0 Unsorted
    chmod 0000 Unsorted

    mkdir -m 0700 /mnt/usb/restic
    echo repo > /mnt/usb/restic/config

    cd /
    umount /mnt/p1 /mnt/p2 /mnt/usb
  '';

  # Stand-in for Home Assistant's notify API: logs every POST as one JSON line.
  fakeHa = pkgs.writeText "fake-ha.py" ''
    import http.server
    import json


    class Handler(http.server.BaseHTTPRequestHandler):
        def do_POST(self):
            body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
            entry = {
                "path": self.path,
                "auth": self.headers.get("Authorization"),
                "body": json.loads(body),
            }
            with open("/var/lib/fake-ha/requests.jsonl", "a") as log:
                log.write(json.dumps(entry) + "\n")
            self.send_response(200)
            self.end_headers()

        def log_message(self, *args):
            pass


    http.server.HTTPServer(("127.0.0.1", 8123), Handler).serve_forever()
  '';
in
pkgs.testers.runNixOSTest {
  name = "nas-base";

  nodes.nas =
    {
      config,
      lib,
      pkgs,
      utils,
      ...
    }:
    {
      imports = [
        inputs.sops-nix.nixosModules.sops
        ../users.nix
        ../storage.nix
        ../samba.nix
      ];

      # qemu-vm.nix replaces `fileSystems` with `virtualisation.fileSystems` (mkVMOverride),
      # so add the pool mounts there, taken from storage.nix itself rather than copied.
      virtualisation.fileSystems =
        (import ../storage.nix {
          inherit
            config
            lib
            pkgs
            utils
            ;
        }).config.fileSystems;

      virtualisation.memorySize = 1536;
      virtualisation.cores = 2;
      # Stand-ins for the 4 IronWolfs, the SN850X, the USB disk and a stray disk. Serials
      # give stable /dev/disk/by-id/virtio-* names; pools ≥ 1 GiB keep mkfs's features.
      virtualisation.emptyDiskImages =
        map
          (d: {
            inherit (d) size;
            driveConfig.deviceExtraOpts.serial = d.serial;
          })
          [
            {
              serial = "hdd1";
              size = 1024;
            }
            {
              serial = "hdd2";
              size = 1024;
            }
            {
              serial = "hdd3";
              size = 1024;
            }
            {
              serial = "hdd4";
              size = 1024;
            }
            {
              serial = "nvme1";
              size = 1280;
            }
            {
              serial = "usb1";
              size = 512;
            }
            {
              serial = "stray1";
              size = 64;
            }
          ];

      # The VM cannot decrypt sops (no NAS host key). The secrets stay declared, so the
      # build still checks them against secrets/nas.yaml, but their activation is skipped,
      # jonaa gets a throwaway password and nas-notify talks to a fake Home Assistant.
      system.activationScripts.setupSecretsForUsers = lib.mkForce "";
      system.activationScripts.setupSecrets = lib.mkForce "";
      users.users.jonaa.hashedPasswordFile = lib.mkForce null;
      users.users.jonaa.password = "test-only";
      # The test driver logs root in with its own (empty) password file.
      users.users.root.hashedPassword = lib.mkForce null;
      nas.notify = {
        urlFile = "/etc/fake-ha/url";
        tokenFile = "/etc/fake-ha/token";
        targetFile = "/etc/fake-ha/target";
      };
      environment.etc = {
        "fake-ha/url".text = "http://127.0.0.1:8123/";
        "fake-ha/token".text = "test-token\n";
        "fake-ha/target".text = "mobile_app_test\n";
      };
      # Up before anything can send (DegradedArray comes early in stage 2).
      systemd.services.fake-ha = {
        description = "Fake Home Assistant notify API";
        wantedBy = [ "sysinit.target" ];
        before = [
          "sysinit.target"
          "mdmonitor.service"
        ];
        unitConfig.DefaultDependencies = false;
        serviceConfig = {
          ExecStart = "${pkgs.python3}/bin/python3 ${fakeHa}";
          StateDirectory = "fake-ha";
        };
      };

      # A cutover list as the dry-run inventory would produce it (excludes: defaults).
      nas.storage.normalizeOwnership.paths = [
        "/volume1/Archive"
        "/volume1/Paperless"
        "/volume1/Media"
        "/home/jonaa"
      ];

      # Phase 4 runs ugreen-btrfstune from the installer image; here the VM is that image.
      environment.systemPackages = [
        pkgs.ugreen-btrfs-progs
        pkgs.iptables
      ];

      # The NAS's lan0 (a .link rename in network.nix). A veth, so nmbd/wsdd get multicast.
      systemd.services.test-lan0 = {
        description = "Test stand-in for lan0";
        wantedBy = [ "multi-user.target" ];
        before = [
          "samba-nmbd.service"
          "samba-smbd.service"
          "samba-wsdd.service"
        ];
        path = [ pkgs.iproute2 ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          ip link add lan0 type veth peer name lan0-peer
          ip addr add 192.168.178.161/24 dev lan0
          ip link set lan0-peer up
          ip link set lan0 up
        '';
      };

      # SSH must not depend on the pools: jonaa's key is in /etc, not in ~/.ssh.
      services.openssh.enable = true;
      users.users.jonaa.openssh.authorizedKeys.keys = [ sshKeys.snakeOilPublicKey ];
    };

  testScript = ''
    PROVISION = "${provision}"
    SSH_KEY = "${sshKeys.snakeOilPrivateKey}"
  ''
  + builtins.readFile ./base.py;
}
