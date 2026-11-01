# NixOS VM tests for the NAS config, exposed as flake checks (checks.x86_64-linux.<name>).
{ pkgs, inputs }:
{
  # Storage, users and Samba on a replica of the real disk stack, through the phase-4
  # UGACL flag clear. nix build path:.#checks.x86_64-linux.nas-base -L
  nas-base = import ./base.nix { inherit pkgs inputs; };
}
