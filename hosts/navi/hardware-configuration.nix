# navi (ThinkPad L450) hardware. Keep the EXISTING LUKS2 → LVM → btrfs (@ @home @nix); no repartition.
{ config, lib, pkgs, modulesPath, ... }:
{
  imports = [ (modulesPath + "/installer/scan/not-detected.nix") ];

  boot.initrd.availableKernelModules = [ "xhci_pci" "ehci_pci" "ahci" "sd_mod" "rtsx_pci_sdmmc" ];
  boot.initrd.kernelModules = [ "dm-snapshot" ];
  boot.kernelModules = [ "kvm-intel" ];
  boot.extraModulePackages = [ ];

  # LUKS2 container on sda2 → LVM (vg-root/vg-swap). Unlocked unattended by a keyfile (slot 1)
  # baked into the initrd on the unencrypted ESP, so it protects nothing; the passphrase in
  # slot 0 stays as fallback. Replace with TPM2 after the STMicro 1.2→2.0 firmware flash.
  boot.initrd.luks.devices."enc-pv" = {
    device = "/dev/disk/by-uuid/44327e45-a4bb-4bdd-8c98-d4f3d34f07eb";
    allowDiscards = true;
    keyFile = "/luks.key";
  };
  boot.initrd.secrets."/luks.key" = "/etc/nixos/luks.key";

  fileSystems."/" = {
    device = "/dev/disk/by-uuid/1e2f6a2a-9b6f-4042-a213-d39c1f87c683";
    fsType = "btrfs";
    options = [ "subvol=@" "compress=zstd:3" "ssd" "discard=async" ];
  };
  fileSystems."/home" = {
    device = "/dev/disk/by-uuid/1e2f6a2a-9b6f-4042-a213-d39c1f87c683";
    fsType = "btrfs";
    options = [ "subvol=@home" "compress=zstd:3" "ssd" "discard=async" ];
  };
  fileSystems."/nix" = {
    device = "/dev/disk/by-uuid/1e2f6a2a-9b6f-4042-a213-d39c1f87c683";
    fsType = "btrfs";
    options = [ "subvol=@nix" "compress=zstd:3" "ssd" "discard=async" ];
  };
  fileSystems."/boot" = {
    device = "/dev/disk/by-uuid/DFE0-CD33";
    fsType = "vfat";
  };

  swapDevices = [ { device = "/dev/disk/by-uuid/35ee3087-2732-4fb8-a3b5-5b9cd63a3f57"; } ];

  nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";
  powerManagement.cpuFreqGovernor = lib.mkDefault "powersave";
}
