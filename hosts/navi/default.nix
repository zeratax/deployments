# navi — Lenovo ThinkPad L450.
# Surface's profile (via ../common.nix + shared desktop modules) + navi's own hardware/boot.
# Deliberately NOTHING from the old 21.05 build (no motoko cruft, no mullvad, etc.).
{ inputs, lib, ... }:
let
  system = "x86_64-linux";
  pkgs-unstable = import inputs.nixpkgs-unstable {
    inherit system;
    config.allowUnfree = true;
  };
in
{
  imports = [
    ./hardware-configuration.nix

    inputs.nixos-hardware.nixosModules.common-pc-laptop
    inputs.nixos-hardware.nixosModules.common-pc-laptop-ssd
    inputs.nixos-hardware.nixosModules.common-cpu-intel
    inputs.niri.nixosModules.niri
    "${inputs.littlesnitch-linux}/modules/littlesnitch.nix"

    ../common.nix
    # Same desktop as surface. (sops.nix + smb.nix intentionally left out until navi has its
    # own sops age-key + the shares are re-encrypted for it — see README.md.)
    ../surface/modules/plasma.nix
    ../surface/modules/niri.nix
  ];

  nixpkgs.overlays = [
    (final: prev: { unstable = pkgs-unstable; })
    inputs.niri.overlays.niri
    inputs.quickshell.overlays.default
    inputs.littlesnitch-linux.overlays.default
  ];
  services.littlesnitch.enable = true;

  networking.hostName = "navi";

  boot = {
    loader = {
      systemd-boot.enable = false;
      efi.canTouchEfiVariables = true;
      limine.enable = true;
      limine.secureBoot.enable = true;
      limine.secureBoot.autoGenerateKeys = true;
      limine.secureBoot.autoEnrollKeys.enable = true;
      timeout = 3;
    };
    initrd.systemd.enable = true;
    kernelParams = [ "quiet" "splash" ];
    plymouth.enable = true;

    # TPM2 LUKS auto-unlock — enable AFTER flashing the STMicro TPM 1.2→2.0 (see README.md):
    # initrd.systemd.tpm2.enable = true;
    # initrd.luks.devices."enc-pv".crypttabExtraOpts = [ "tpm2-device=auto" "tpm2-pcrs=7" ];
  };

  system.stateVersion = "26.05";
}
