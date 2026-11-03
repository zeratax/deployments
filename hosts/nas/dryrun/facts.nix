# Measured production facts the dry run is built around (source of truth: ../README.md,
# surveyed on-box 2026-11-01). Shared by the image (./default.nix, rendered into
# /etc/dryrun/facts.env for the procedure scripts) and the VM test (./test.nix), which
# rebuilds the same disk identities with QEMU so the scripts run unchanged against it.
rec {
  hostName = "nas-dryrun";
  productName = "DXP8800 Plus"; # DMI product name, checked by the launcher before kexec

  # Named lan0/lan1 by permanent MAC, like the real config: the kernel probes 57:00.0 (:41)
  # first as eth0, so renaming the other port to a kernel-style ethN collides.
  nic = {
    name = "lan0";
    mac = "6c:1f:f7:a8:7e:40"; # AQC113, PCI 0000:58:00.0, the cabled port (eth0 on UGOS)
    mac2 = "6c:1f:f7:a8:7e:41"; # AQC113, PCI 0000:57:00.0, unused: lan1, left unconfigured
    address = "192.168.178.161/24";
    lan = "192.168.178.0/24"; # the only network sshd answers to
    gateway = "192.168.178.1";
    dns = "192.168.178.1";
    ipv6Token = "static:::155"; # the interface-ID the Fritz!Box pinhole expects
  };

  # Disks as `model`/`serial` pairs; udev turns them into the /dev/disk/by-id names below.
  hdds = [
    {
      model = "ST16000NE000-3UN101";
      serial = "WVT0MSDS";
    }
    {
      model = "ST16000NE000-3UN101";
      serial = "WVT0MY7R";
    }
    {
      model = "ST16000NE000-3UN101";
      serial = "WVT0MSC6";
    }
    {
      model = "ST16000NE000-3UN101";
      serial = "WVT0NCMZ";
    }
  ];
  dataNvme = {
    model = "WD_BLACK SN850X 4000GB";
    serial = "25444M802582";
  };
  systemNvme = {
    model = "YSO128GTLCW-E3C-2";
    serial = "511250701135012045";
  };
  systemNvmeBytes = 128035676160; # 250069680 sectors (sysfs, 2026-11-02)
  usbDisk = {
    model = "WDC WD50NMZW-59BCBS0";
    serial = "WD-WX42D7185X1C";
  };

  ataId = d: "ata-${builtins.replaceStrings [ " " ] [ "_" ] d.model}_${d.serial}";
  nvmeId = d: "nvme-${builtins.replaceStrings [ " " ] [ "_" ] d.model}_${d.serial}";

  md1 = {
    uuid = "164583b8:e16c884d:005d2c82:91bbdc04";
    level = "raid5";
    devices = 4;
    members = map (d: "${ataId d}-part2") hdds;
  };
  md2 = {
    uuid = "fb3d12fc:aa3e0f6b:8b45542f:e2c01069";
    level = "raid1";
    devices = 1;
    members = [ "${nvmeId dataNvme}-part2" ];
  };
  mdName = "NAS:UGREEN-DATA-x86_64-53AA08"; # same on both arrays, so always assemble by UUID

  pool1 = {
    vg = "ug_8EE69B_1764234679_pool1";
    lv = "volume1";
    fsUuid = "61f5bbb2-4833-496b-875c-7758e10f8910";
    label = "pool1";
    subvolumes = 167;
    namedSubvolumes = [
      "Media"
      "@snapshot"
      "Projects"
      "Resources"
      "Paperless"
      "@home"
      "@home/jonaa"
      "@home/ingo"
      "Archive"
      "Games"
    ];
    shareRoots = [
      "Media"
      "Paperless"
      "Archive"
      "Games"
      "Projects"
      "Resources"
    ];
  };
  pool2 = {
    vg = "ug_8EE69B_1764613608_pool2";
    lv = "volume1";
    fsUuid = "b5b06d4e-7faf-427e-a517-2646c340ce1a";
    label = "pool2";
    subvolumes = 3;
    namedSubvolumes = [
      "Unsorted"
      "@nix"
    ];
    shareRoots = [ "Unsorted" ];
  };

  incompatUgacl = "0x4000000000000361";
  incompatStock = "0x361";
  # The last 8 bytes of every 4 KiB superblock copy (64 KiB, 64 MiB, 256 GiB) of both pool LVs,
  # read with O_DIRECT on 2026-11-03: s_ugacl_magic 0xBA9C6F10 and s_archive_version 1, which
  # `ugreen-btrfstune --ugacl 1` writes and `--ugacl 0` zeroes.
  ugaclTail = "10 6f 9c ba 01 00 00 00";
  stockTail = "00 00 00 00 00 00 00 00";

  usbLabel = "tier1-backup";
  # restic set from backup.sh, restricted to trees whose files never change after creation,
  # so "same size + mtime as in the snapshot" is a meaningful precondition for comparing hashes.
  resticSamplePaths = [
    "/volume1/Paperless"
    "/volume1/Media/Photos"
    "/volume1/@home/jonaa"
  ];

  watchdogIdentity = "IT87 WDT";
  upsUsbId = "0764:0501";

  # Jona's age key (public half): the system-disk image of step 08 is encrypted to it.
  ageRecipient = "age18uvwwzlnhlts8rc2q3p57da3sh8fjpg3ur7ltjn8wtxem0mu5f5sjtwxdc";

  # The NAS's SSH host keys (public halves, UGOS /etc/ssh/*.pub, unchanged since 2025-12-01).
  # The installer carries the private halves over; the launcher refuses other keys.
  hostKeys = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEHDhFRDYozZg76ZA1QZ6TUZXCtQnqkO+6Rt7PBhV4Hi"
    "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBAUDyHlVXMfHH1Zpul4+CvxbVubDQNbmwhdXdz1MhKB1pPMq3gLTkkCnh4CJGfBRdLysE2jgtB4ipenFWS5VwvM="
    "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQDwuK6Xh/4dbqAJVNL5oTU6rN92SXitT4PLLXpoPmKRINtAUQbu6Z63AfqcgJNJmHPaE5+BCn0Ia1PLsFu2kGhyYgpB9eP+ZFKDWaBxmnngdPyP8cmnYgfcLnnKDVgr4kid85MyyRJNKpoosNKzjxZLIqQF7k3WQdkqaelP4n6sKbU9ujSPXNb3472hLEwLGaEkbM415VeNKRp3j+iWVv0io2rekxVDU9idD+E+DpaN/DVqcD/F8Le1Ts7H535oOQUpYk5xnfvNds289Ul4SYL+Inu3bYwemWRz0bAiEAYgzU655jMC/8nJHEYPLp9OSwpJ8Ekb66yP85ZFzyUeU1VcDw+VLzCnSBhZDy5W6RLow1bncNLCIjPp8BKs/PepYwOqTu4Jl3geb1PgkHr2EIXLGXqM3Pq7QM1ivTojyV52u1sOf0+u6Phe+hf/HIc12wi0BOwCKuhRIhVP+ewSe2SL7xVRLwX6xkaWiaXdSgz5r1rrSoXYAt3vzGumqfPBUqM="
  ];
  # ssh-to-age of the ed25519 one: the NAS recipient in ../.sops.yaml (checked at build time).
  nasAgeRecipient = "age1ckreyt42lelfvsl6vjt7ey4tcfef5yce96wc3nauufqp0w86cphq08kdk7";

  # uid:gid:supplementary groups, as on UGOS (README "Users and groups").
  jonaa = "1000:10:10,100,121,133,1000";
  ingo = "1001:100:100,133,1000";
}
