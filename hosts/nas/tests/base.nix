# checks.x86_64-linux.nas-base: users.nix + storage.nix + samba.nix on a replica of the
# NAS disk stack (README.md §Storage stack), walked through the phase-4 story:
#   1. first boot, no pools yet: boot completes; provision the replica with the production
#      ids/names/UUIDs and set the UGACL bit on both pools, as UGOS has them
#   2. reboot: md/LVM come up, the stock kernel refuses both pools, the box still boots,
#      and nothing (Samba, btrbk, scrub, jonaa's user manager) touches the empty mounts
#   3. clear the bit by hand and mount: share/home roots fixed; reboot: everything up
#   4. Samba access matrix, force user, recycle bin; btrbk; scrub; mdadm event logging
{ pkgs, inputs }:
let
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
    mkdir -p @home/jonaa/.config/systemd/user
    echo jonaa > @home/jonaa/notes.txt
    echo ingo > @home/ingo/notes.txt
    # Contents are plain POSIX: jonaa:admin 0770; homes as measured on UGOS.
    chown -R 1000:10 $shares @home/jonaa
    chmod -R 0770 $shares
    chmod 0700 @home/jonaa
    chown -R 1001:10 @home/ingo
    chmod -R 0770 @home/ingo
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
        }).fileSystems;

      virtualisation.memorySize = 1536;
      virtualisation.cores = 2;
      # Stand-ins for the 4 IronWolfs, the SN850X and the USB disk. The serials give stable
      # /dev/disk/by-id/virtio-* names; pools ≥ 1 GiB so mkfs keeps the production features.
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
          ];

      # The VM cannot decrypt sops (no NAS host key). The secret stays declared, so the build
      # still checks it against secrets/nas.yaml, but its activation is skipped and jonaa
      # gets a throwaway password instead.
      system.activationScripts.setupSecretsForUsers = lib.mkForce "";
      users.users.jonaa.hashedPasswordFile = lib.mkForce null;
      users.users.jonaa.password = "test-only";
      # The test driver logs root in with its own (empty) password file.
      users.users.root.hashedPassword = lib.mkForce null;

      # Only to show that SSH does not depend on the pools.
      services.openssh.enable = true;
    };

  testScript = ''
    import shlex

    LV1 = "/dev/mapper/ug_8EE69B_1764234679_pool1-volume1"
    LV2 = "/dev/mapper/ug_8EE69B_1764613608_pool2-volume1"
    POOL_MOUNTS = ["volume1.mount", "home.mount", "volume2.mount"]
    USB_MOUNT = "mnt-tier1\\x2dbackup.mount"
    MOUNT_POINTS = ["/volume1", "/home", "/volume2"]
    SHARE_ROOTS = [f"/volume1/{s}" for s in ["Media", "Archive", "Paperless", "Projects", "Resources", "Games"]] + ["/volume2/Unsorted"]


    def q(*args):
        return " ".join(shlex.quote(a) for a in args)


    def stat(path):
        return nas.succeed(f"stat -c '%U:%G %a' {shlex.quote(path)}").strip()


    def super_flags(dev):
        flags = {}
        for line in nas.succeed(f"btrfs inspect-internal dump-super {dev}").splitlines():
            parts = line.split()
            if len(parts) == 2 and parts[0] in ("incompat_flags", "compat_ro_flags"):
                flags[parts[0]] = parts[1]
        return flags["incompat_flags"], flags["compat_ro_flags"]


    def assert_empty_mount_points():
        # Nothing may ever be created under an unmounted pool's mount point (which may not
        # even exist yet before systemd first tried to mount there).
        left = nas.succeed("for d in /volume1 /volume2 /home; do test ! -e $d || find $d -mindepth 1; done")
        assert left == "", f"files under empty mount points:\n{left}"


    def never_started(unit):
        ts = nas.succeed(f"systemctl show -P ExecMainStartTimestampMonotonic {shlex.quote(unit)}").strip()
        assert ts == "0", f"{unit} ran (ExecMainStartTimestampMonotonic={ts})"


    nas.start()
    # No pools yet. The nofail mounts wait (device timeout) for devices that do not exist;
    # SSH must not care. multi-user.target does wait for them, through samba.target.
    nas.wait_for_unit("sshd.service")

    with subtest("accounts keep the UGOS ids"):
        for user, uid, gid in [("jonaa", 1000, 10), ("ingo", 1001, 100), ("paperless", 1002, 100), ("homeassistant", 1003, 10)]:
            nas.succeed(f"test $(id -u {user}) = {uid} && test $(id -g {user}) = {gid}")
        for group, gid in [("admin", 10), ("users", 100), ("ughomeusers", 133), ("Family", 1000)]:
            nas.succeed(f"test $(getent group {group} | cut -d: -f3) = {gid}")
        for group in ["users", "ughomeusers", "Family", "wheel", "video", "render"]:
            nas.succeed(f"id -nG jonaa | grep -qw {group}")
        for group in ["ughomeusers", "Family"]:
            nas.succeed(f"id -nG ingo | grep -qw {group}")
        nas.succeed("id -nG homeassistant | grep -qw users")
        for user in ["ingo", "paperless", "homeassistant"]:
            nas.succeed(f"getent passwd {user} | grep -q '/nologin$'")
        nas.succeed("test \"$(getent shadow homeassistant | cut -d: -f2)\" = '!'")
        nas.wait_until_succeeds("test -f /var/lib/systemd/linger/jonaa")
        nas.succeed("systemctl cat user@1000.service | grep -qx 'RequiresMountsFor=/home/jonaa'")

    with subtest("first boot without pools: nothing is mounted or created"):
        for m in MOUNT_POINTS + ["/mnt/tier1-backup"]:
            nas.fail(f"mountpoint -q {m}")
        # Cancel the waiting mount jobs, and mask the units until the next boot so nothing
        # can mount a half-provisioned pool.
        nas.succeed("systemctl stop " + q(*POOL_MOUNTS, USB_MOUNT))
        nas.succeed("systemctl mask --runtime " + q(*POOL_MOUNTS, USB_MOUNT))
        nas.wait_for_unit("multi-user.target")
        assert_empty_mount_points()
        for unit in ["samba-smbd.service", "user@1000.service"]:
            nas.fail(f"systemctl is-active {unit}")
            never_started(unit)

    with subtest("provision the replica and set the UGACL bit"):
        nas.succeed("${provision}")
        for lv in [LV1, LV2]:
            assert super_flags(lv) == ("0x361", "0x3"), super_flags(lv)
            nas.succeed(f"ugreen-btrfstune --ugacl 1 {lv}")
            assert super_flags(lv)[0] == "0x4000000000000361", super_flags(lv)
            # Stock btrfs-progs refuse it now, like the stock kernel will.
            nas.fail(f"btrfs check --readonly {lv}")

    nas.shutdown()
    nas.start()
    nas.wait_for_unit("multi-user.target")

    with subtest("UGACL still set: arrays and LVs come up, the pools do not mount"):
        nas.wait_for_unit("sshd.service")
        nas.wait_until_succeeds("test -b /dev/md1 && test -b /dev/md2")
        nas.succeed("mdadm --detail /dev/md1 | grep -q 'UUID : 164583b8:e16c884d:005d2c82:91bbdc04'")
        nas.succeed("mdadm --detail /dev/md2 | grep -q 'UUID : fb3d12fc:aa3e0f6b:8b45542f:e2c01069'")
        # (assembled arrays that saw no write yet show up as "active (auto-read-only)")
        nas.succeed("grep -A1 -E '^md1 : active( \\(auto-read-only\\))? raid5' /proc/mdstat | grep -qF '[4/4] [UUUU]'")
        nas.succeed("grep -A1 -E '^md2 : active( \\(auto-read-only\\))? raid1' /proc/mdstat | grep -qF '[1/1] [U]'")
        for vg in ["ug_8EE69B_1764234679_pool1", "ug_8EE69B_1764613608_pool2"]:
            nas.wait_until_succeeds(f"test \"$(lvs --noheadings -o lv_active {vg}/volume1 | tr -d ' ')\" = active")
        for m in POOL_MOUNTS:
            nas.wait_until_succeeds(f"systemctl is-failed {m}")
        nas.succeed("journalctl -k -b | grep -q 'unknown incompat features'")
        # The USB disk is stock btrfs and mounts.
        nas.wait_for_unit(USB_MOUNT)
        nas.succeed("test \"$(findmnt -n -o UUID /mnt/tier1-backup)\" = a7b6f2a4-7b44-44f6-bcfd-96b1fe970c1d")

    with subtest("UGACL still set: nothing runs against the empty mount points"):
        # Let the boot transaction finish first (failed mounts make the state "degraded").
        state = nas.execute("systemctl is-system-running --wait")[1].strip()
        assert state in ("running", "degraded"), state
        for unit in ["samba-smbd.service", "samba-nmbd.service", "user@1000.service"]:
            nas.fail(f"systemctl is-active {unit}")
            never_started(unit)
        # What the timers would do: each start must be refused, not run on an empty dir.
        for unit in ["samba-smbd.service", "btrbk-pool1.service", "btrbk-pool2.service",
                     "btrfs-scrub@volume1.service", "btrfs-scrub@volume2.service", "user@1000.service"]:
            nas.fail(f"systemctl start {unit}")
            never_started(unit)
        nas.fail("test -e /home/jonaa")
        assert_empty_mount_points()

    with subtest("phase 4: clear the UGACL bit and mount by hand"):
        # As in the real runbook: nothing (e.g. the midnight btrbk timer) may mount a pool
        # between the flag clear and the check.
        nas.succeed("systemctl mask --runtime " + q(*POOL_MOUNTS))
        for lv in [LV1, LV2]:
            nas.succeed(f"ugreen-btrfstune --ugacl 0 {lv}")
            assert super_flags(lv) == ("0x361", "0x3"), super_flags(lv)
            nas.succeed(f"btrfs check --readonly {lv}")
        nas.succeed("systemctl unmask --runtime " + q(*POOL_MOUNTS))
        # Each refused start above was a failed mount attempt, so the mounts hit systemd's
        # start rate limit. The real runbook needs the same reset before mounting.
        nas.succeed("systemctl reset-failed " + q(*POOL_MOUNTS))
        nas.succeed("systemctl start " + q(*POOL_MOUNTS))
        # The roots are fixed as soon as each pool is mounted (nas-roots-*), non-recursively.
        for root in SHARE_ROOTS:
            nas.wait_until_succeeds(f"test \"$(stat -c '%U:%G %a' {root})\" = 'jonaa:admin 770'")
        nas.wait_until_succeeds("test \"$(stat -c '%U:%G %a' /home/ingo)\" = 'ingo:admin 770'")
        assert stat("/home/jonaa") == "jonaa:admin 700", stat("/home/jonaa")
        assert stat("/volume1/Media/sub/file.txt") == "jonaa:admin 770"
        # Break one root again: the next boot has to repair it by itself.
        nas.succeed("chown root:root /volume1/Games && chmod 0000 /volume1/Games")

    nas.shutdown()
    nas.start()
    nas.wait_for_unit("multi-user.target")

    with subtest("flag cleared: everything comes up at boot"):
        for m in POOL_MOUNTS + [USB_MOUNT]:
            nas.wait_for_unit(m)
        for m, fsroot in [("/volume1", "/"), ("/home", "/@home"), ("/volume2", "/")]:
            nas.succeed(f"test \"$(findmnt -n -o FSROOT {m})\" = {fsroot}")
            nas.succeed(f"findmnt -n -o OPTIONS {m} | tr , '\\n' | grep -qx noatime")
        nas.succeed("test \"$(findmnt -n -o UUID /volume1)\" = 61f5bbb2-4833-496b-875c-7758e10f8910")
        nas.succeed("test \"$(findmnt -n -o UUID /volume2)\" = b5b06d4e-7faf-427e-a517-2646c340ce1a")
        for root in SHARE_ROOTS:
            nas.wait_until_succeeds(f"test \"$(stat -c '%U:%G %a' {root})\" = 'jonaa:admin 770'")
        assert stat("/home/jonaa") == "jonaa:admin 700"
        assert stat("/home/ingo") == "ingo:admin 770"
        nas.wait_for_unit("user@1000.service")
        nas.wait_for_unit("samba-smbd.service")
        nas.wait_for_open_port(445)

    PASSWORDS = {u: f"{u}-smb" for u in ["jonaa", "ingo", "paperless", "homeassistant"]}
    GATED = {
        # share: (path, recycle bin)
        "Media": ("/volume1/Media", False),
        "Paperless": ("/volume1/Paperless", True),
        "Archive": ("/volume1/Archive", True),
        "Games": ("/volume1/Games", True),
        "Projects": ("/volume1/Projects", True),
        "Resources": ("/volume1/Resources", True),
        "Unsorted": ("/volume2/Unsorted", False),
    }
    HOMES = {"jonaa": ("/home/jonaa", "jonaa:admin"), "ingo": ("/home/ingo", "ingo:users")}
    WRITABLE = {
        "jonaa": set(GATED) | {"personal_folder"},
        "ingo": {"Media", "Paperless", "personal_folder"},
        "paperless": {"Media", "Paperless", "Projects", "Resources", "Unsorted"},
        "homeassistant": set(),
    }
    ALL_SHARES = list(GATED) + ["personal_folder", "tier1-backup"]


    def smb(user, share, commands):
        return f"smbclient //localhost/{share} -U {user}%{PASSWORDS[user]} -c {shlex.quote(commands)} 2>&1"


    def check_writable(user, share):
        if share == "personal_folder":
            path, owner = HOMES[user]
            recycle = True
        else:
            (path, recycle), owner = GATED[share], "jonaa:admin"  # force user/group
        probe = f"probe-{user}"
        nas.succeed(smb(user, share, f"put /etc/hostname {probe}.txt; mkdir {probe}.d"))
        assert stat(f"{path}/{probe}.txt") == f"{owner} 660", (user, share, stat(f"{path}/{probe}.txt"))
        assert stat(f"{path}/{probe}.d") == f"{owner} 770", (user, share, stat(f"{path}/{probe}.d"))
        nas.succeed(smb(user, share, f"get {probe}.txt /dev/null; del {probe}.txt; rmdir {probe}.d"))
        nas.fail(f"test -e {path}/{probe}.txt -o -e {path}/{probe}.d")
        if recycle:
            nas.succeed(f"test -f '{path}/#recycle/{probe}.txt'")
        else:
            nas.fail(f"test -e '{path}/#recycle'")


    def check_denied(user, share):
        out = nas.fail(smb(user, share, "ls"))
        assert "NT_STATUS_ACCESS_DENIED" in out or "NT_STATUS_BAD_NETWORK_NAME" in out, (user, share, out)


    with subtest("samba: access matrix"):
        for user, pw in PASSWORDS.items():
            nas.succeed(f"printf '%s\\n%s\\n' {pw} {pw} | smbpasswd -a -s {user}")
        for user in PASSWORDS:
            for share in ALL_SHARES:
                if share in WRITABLE[user]:
                    check_writable(user, share)
                elif share == "tier1-backup" and user == "jonaa":
                    # read-only for @admin
                    assert "restic" in nas.succeed(smb(user, share, "ls"))
                    out = nas.execute(smb(user, share, "put /etc/hostname probe.txt"))[1]
                    assert "NT_STATUS_ACCESS_DENIED" in out or "NT_STATUS_MEDIA_WRITE_PROTECTED" in out, out
                    nas.fail("test -e /mnt/tier1-backup/probe.txt")
                else:
                    check_denied(user, share)
        # Hidden in the share list as well (access based share enum).
        listing = nas.execute(f"smbclient -L localhost -U ingo%{PASSWORDS['ingo']} 2>&1")[1]
        visible = {line.split()[0] for line in listing.splitlines() if " Disk " in f" {line} "}
        assert visible == {"Media", "Paperless", "personal_folder"}, listing

    with subtest("samba: a share whose pool is gone refuses connections"):
        nas.succeed("umount /mnt/tier1-backup")
        check_denied("jonaa", "tier1-backup")
        nas.succeed("systemctl start " + q(USB_MOUNT))

    with subtest("btrbk: daily snapshots into @btrbk"):
        nas.succeed("systemctl start btrbk-pool1.service btrbk-pool2.service")
        assert stat("/volume1/@btrbk") == "root:admin 750"
        assert stat("/volume2/@btrbk") == "root:admin 750"
        for pool, names in [("/volume1", ["Archive", "Paperless", "Projects", "Resources", "Games", "home-jonaa", "home-ingo"]),
                            ("/volume2", ["pool2", "Unsorted"])]:
            for name in names:
                snaps = nas.succeed(f"ls -d {pool}/@btrbk/{name}.*").split()
                assert len(snaps) == 1, snaps
                nas.succeed(f"btrfs subvolume show {snaps[0]} | grep -q 'Flags:.*readonly'")
        nas.fail("ls -d /volume1/@btrbk/Media.*")
        nas.succeed("test -f /volume1/@btrbk/Archive.*/readme.txt")
        nas.succeed("test -f /volume1/@btrbk/home-jonaa.*/notes.txt")
        nas.succeed("test -f /volume2/@btrbk/pool2.*/docker/stack/compose.yaml")
        nas.succeed("test -f /volume2/@btrbk/Unsorted.*/file.txt")
        # UGOS's snapshot tree is left alone.
        nas.succeed("btrfs subvolume show /volume1/@snapshot/share_folder/Archive/2026-10-31 | grep -q 'Flags:.*readonly'")
        nas.succeed("systemctl is-active btrbk-pool1.timer btrbk-pool2.timer")

    with subtest("monthly scrub of both pools"):
        timers = nas.succeed("systemctl list-timers --all --no-legend 'btrfs-scrub@*'").strip().splitlines()
        assert sorted(t.split()[-2] for t in timers) == ["btrfs-scrub@volume1.timer", "btrfs-scrub@volume2.timer"], timers
        nas.succeed("systemctl start --wait btrfs-scrub@volume1.service btrfs-scrub@volume2.service")

    with subtest("mdadm events reach the journal"):
        nas.succeed("systemctl is-active mdmonitor.service")
        # --no-sharing: mdmonitor.service already holds the scan-mode lock
        nas.succeed("mdadm --monitor --scan --oneshot --test --no-sharing")
        for md in ["/dev/md1", "/dev/md2"]:
            nas.wait_until_succeeds(f"journalctl -t mdadm-event | grep -q 'TestMessage on {md}'")
  '';
}
