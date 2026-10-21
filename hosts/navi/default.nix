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

  # Mostly plugged in: keep the battery between 40 and 80 % (thinkpad_acpi thresholds).
  # udev, not tmpfiles: BAT0 shows up after tmpfiles-setup has already run.
  services.udev.extraRules = ''
    SUBSYSTEM=="power_supply", KERNEL=="BAT0", ATTR{charge_control_start_threshold}="40", ATTR{charge_control_end_threshold}="80"
  '';

  # Remote access. Upgraded in place from 21.05, so motoko (and its home) stays until
  # ~/sync replication is confirmed. jonaa starts without a password (key login only); set
  # one with `sudo passwd jonaa` (users are mutable, so it sticks).
  services.openssh = {
    enable = lib.mkForce true;
    settings.PasswordAuthentication = false;
  };
  users.users.jonaa = {
    initialPassword = lib.mkForce null;
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOKkOZNideZQpc+HVcPt/UcAyOMYAuMNuCK5JZ/kxm8w jonaa@surface"
    ];
  };
  users.users.motoko = {
    isNormalUser = true;
    extraGroups = [ "wheel" "networkmanager" ];
    openssh.authorizedKeys.keys = [
      "ssh-rsa AAAAB3NzaC1yc2EAAAABJQAAAQEA5K62E/ZFLEOIQmzKClxVAP5GmR+6ir+hWxPxK9XfvMZtTtCcnhXBnXNfQlSrX301INy9DiVfN+bRYHS3LU7TUfEcd6E5iwCOH6o9nRVZS7IkJDN/cw0m3co7cFeoayNZylIeACVfM7DwBjzzOXMV3T4hN5LbHkpv63CNTTTQqBaak+CZBQFmzMgIYGiEAi5a3yzZFpVh46JkaasDO2C9SfTNBIuCfaUIAbMbXb09B6FsirBdhndEI2fpT+1jYM0PUeqnxDbYuv5UDwDgKADo/HBAid1X4srJZzMjcnFjtwrazk3/DzyICnZM4R6xuw4cOYiDgfbfYsLYaT70YqFPUw=="
    ];
  };

  boot = {
    loader = {
      # Stay on the existing systemd-boot for the remote in-place upgrade. Switch to Limine +
      # secure-boot auto-enroll when someone is at the machine (firmware is in user mode, not
      # setup mode, so auto-enroll needs a BIOS key reset first).
      systemd-boot.enable = true;
      systemd-boot.configurationLimit = 10;
      efi.canTouchEfiVariables = true;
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
