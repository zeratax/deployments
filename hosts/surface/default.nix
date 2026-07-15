# surface — Microsoft Surface Pro 8.
# Migrated verbatim from ~/git/nixos-config (still on nixpkgs 25.11 — bump to 26.05 later).
{ inputs, ... }:
let
  system = "x86_64-linux";
  pkgs-unstable = import inputs.nixpkgs-unstable {
    inherit system;
    config.allowUnfree = true;
  };
in
{
  imports = [
    # (26.05 ships Limine secure-boot + plasma-login-manager natively — the old
    #  "pull these from unstable" hacks from 25.11 are dropped.)
    inputs.disko.nixosModules.disko
    inputs.nixos-hardware.nixosModules.microsoft-surface-pro-intel
    inputs.sops-nix.nixosModules.sops
    inputs.niri.nixosModules.niri
    "${inputs.littlesnitch-linux}/modules/littlesnitch.nix"

    ./disko.nix
    ./hardware-configuration.nix
    ./modules/base.nix
    ./modules/gaming.nix
    ./modules/sops.nix
    ./modules/smb.nix
    ./modules/plasma.nix
    ./modules/niri.nix
  ];

  nixpkgs.overlays = [
    (final: prev: { unstable = pkgs-unstable; })
    inputs.niri.overlays.niri
    inputs.quickshell.overlays.default
    inputs.littlesnitch-linux.overlays.default
  ];

  services.littlesnitch.enable = true;
  modules.gaming.enable = true;
}
