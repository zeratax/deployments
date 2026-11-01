# Disk layout of the SYSTEM NVMe, and nothing else.
#
# !!! NEVER ADD ANOTHER DISK TO THIS FILE !!!
# disko formats whatever is listed under `disko.devices`. The HDDs, the data NVMe and the USB
# backup drive hold 38 TB of data and are described in storage.nix (assemble/mount only, never
# format). Device names like nvme0n1/sda are not stable on this box (the two NVMes swapped names
# between boots), so the disk is addressed by its full by-id path and nothing else.
#
# `disko` only ever runs from the install procedure (hosts/nas/README.md, phase 4), never from
# the running system; this file's other job is to generate fileSystems/swapDevices.
{ ... }:
let
  # zstd:1 is cheap on the i5 and still halves /nix; noatime saves pointless metadata writes.
  # (Compression is a per-filesystem btrfs option: the first mount, "/", decides for all.)
  opts = [
    "compress=zstd:1"
    "noatime"
  ];
in
{
  disko.devices.disk.system = {
    type = "disk";
    device = "/dev/disk/by-id/nvme-YSO128GTLCW-E3C-2_511250701135012045";
    content = {
      type = "gpt";
      partitions = {
        ESP = {
          size = "1G";
          type = "EF00";
          content = {
            type = "filesystem";
            format = "vfat";
            mountpoint = "/boot";
            # umask: keep the random seed and loader entries away from non-root users.
            mountOptions = [ "umask=0077" ];
          };
        };

        root = {
          size = "100%";
          content = {
            type = "btrfs";
            # No -f: mkfs must refuse if something is already on the partition.
            extraArgs = [
              "-L"
              "nixos"
            ];
            subvolumes = {
              "@root" = {
                mountpoint = "/";
                mountOptions = opts;
              };
              "@nix" = {
                mountpoint = "/nix";
                mountOptions = opts;
              };
              # Own subvolume so the journal survives a rollback of @root.
              "@log" = {
                mountpoint = "/var/log";
                mountOptions = opts;
              };
              # A btrfs swapfile must live on a subvolume without snapshots; disko creates it
              # with `btrfs filesystem mkswapfile` (NOCOW, uncompressed). Priority is left to
              # the kernel (negative), so the zram swap in base.nix is always used first.
              "@swap" = {
                mountpoint = "/swap";
                mountOptions = [ "noatime" ];
                swap.swapfile.size = "8G";
              };
            };
          };
        };
      };
    };
  };
}
