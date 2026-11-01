# nas — UGREEN DXP8800 Plus, NixOS (nixos-unstable). Facts and decisions: ./README.md.
#
# Step A (cutover): the OS changes, every container keeps running unchanged on the same
# docker data-root. Step B (later): services move to native modules one at a time.
{ inputs, ... }:
{
  imports = [
    inputs.disko.nixosModules.disko
    inputs.sops-nix.nixosModules.sops
    ./base.nix
    ./hardware.nix
    ./disko.nix
    ./storage.nix
    ./users.nix
    ./network.nix
    ./ssh.nix
    ./samba.nix
    ./ups.nix
    ./docker.nix
    ./backup
    ./user-services.nix
  ];

  nixpkgs.overlays = [ (import ../../pkgs/overlay.nix) ];
  nixpkgs.config.allowUnfree = true;

  networking.hostName = "nas";
  system.stateVersion = "26.11";
}
