# Shared, host-agnostic base — the non-hardware, non-Surface parts of surface's base.nix,
# so navi gets the same profile. (surface still uses its own base.nix; it can be refactored
# to import this later.) NO hostname / boot / stateVersion here — those are per-host.
{ config, pkgs, lib, inputs, ... }:
{
  networking.networkmanager.enable = true;

  time.timeZone = "Europe/Berlin";
  i18n.defaultLocale = "en_US.UTF-8";
  i18n.extraLocaleSettings = {
    LC_ADDRESS = "de_DE.UTF-8";
    LC_IDENTIFICATION = "de_DE.UTF-8";
    LC_MEASUREMENT = "de_DE.UTF-8";
    LC_MONETARY = "de_DE.UTF-8";
    LC_NAME = "de_DE.UTF-8";
    LC_NUMERIC = "de_DE.UTF-8";
    LC_PAPER = "de_DE.UTF-8";
    LC_TELEPHONE = "de_DE.UTF-8";
    LC_TIME = "de_DE.UTF-8";
  };

  hardware.graphics = { enable = true; enable32Bit = true; };
  hardware.bluetooth = { enable = true; powerOnBoot = true; };

  services.pipewire = {
    enable = true;
    alsa.enable = true;
    alsa.support32Bit = true;
    pulse.enable = true;
    wireplumber.enable = true;
  };
  services.pulseaudio.enable = false;
  security.rtkit.enable = true;

  services.power-profiles-daemon.enable = true;
  services.fwupd.enable = true; # also the path to navi's BIOS + TPM 1.2→2.0 firmware update
  services.thermald.enable = true;

  nix = {
    settings = {
      experimental-features = [ "nix-command" "flakes" ];
      auto-optimise-store = true;
      trusted-users = [ "root" "@wheel" ];
      substituters = [
        "https://cache.nixos.org"
        "https://nix-community.cachix.org"
        "https://niri.cachix.org"
      ];
      trusted-public-keys = [
        "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY="
        "nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs="
        "niri.cachix.org-1:Wv0OmO7PsuocRKzfDoJ3mulSl7Z6oezYhGhR+3W2964="
      ];
    };
    gc = { automatic = true; dates = "weekly"; options = "--delete-older-than 14d"; };
  };
  nixpkgs.config.allowUnfree = true;

  environment.systemPackages = with pkgs; [
    vim wget curl htop btop file unzip zip p7zip
    lm_sensors pciutils usbutils sbctl sops ssh-to-age
  ];

  programs.git.enable = true;
  programs.firefox = {
    enable = true;
    preferences = { "widget.use-xdg-desktop-portal.file-picker" = 1; };
  };

  services.printing.enable = true;
  services.openssh.enable = false;
  services.tailscale = { enable = true; openFirewall = true; };
  programs.kdeconnect.enable = true;

  networking.firewall.enable = true;
  security.sudo = { enable = true; wheelNeedsPassword = true; };
  security.polkit.enable = true;

  users.users.jonaa = {
    isNormalUser = true;
    extraGroups = [ "wheel" "networkmanager" "video" "input" ];
    initialPassword = "changeme";
  };

  fonts = {
    enableDefaultPackages = true;
    packages = with pkgs; [
      noto-fonts
      noto-fonts-cjk-sans
      noto-fonts-color-emoji
      liberation_ttf
      nerd-fonts.fira-code
      nerd-fonts.jetbrains-mono
      inter
    ];
    fontconfig.defaultFonts = {
      serif = [ "Noto Serif" ];
      sansSerif = [ "Inter" "Noto Sans" ];
      monospace = [ "JetBrainsMono Nerd Font" "FiraCode Nerd Font" ];
    };
  };

  services.flatpak.enable = true;
  services.gvfs.enable = true;
}
