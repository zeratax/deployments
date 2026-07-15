{
  description = "Personal infrastructure — NixOS + home-manager, deployed with deploy-rs";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
    nixpkgs-unstable.url = "github:NixOS/nixpkgs/nixos-unstable";
    nixos-hardware.url = "github:NixOS/nixos-hardware/master";

    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    deploy-rs = {
      url = "github:serokell/deploy-rs";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Home-manager configs live in the standalone dotfiles repo (also used on WSL@work).
    # Referenced as a flake INPUT, never vendored — so a fresh PC can run
    #   home-manager switch --flake github:zeratax/deployments#jonaa@<host>
    # and dotfiles is pulled in transitively; dotfiles stays independently usable.
    dotfiles.url = "github:zeratax/dotfiles";

    # ── surface desktop inputs (migrated from the old nixos-config flake) ──
    niri = {
      url = "github:sodiboo/niri-flake";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
    quickshell = {
      url = "github:outfoxxed/quickshell";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
    chaotic-nyx.url = "github:siryoussef/nyx";
    millennium = {
      url = "github:SteamClientHomebrew/Millennium?dir=packages/nix";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
    littlesnitch-linux = {
      url = "github:noblepayne/littlesnitch-linux-flake";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
  };

  outputs =
    { self, nixpkgs, deploy-rs, dotfiles, ... }@inputs:
    let
      system = "x86_64-linux";
      deployLib = deploy-rs.lib.${system};

      mkNixos =
        nixpkgs': host:
        nixpkgs'.lib.nixosSystem {
          inherit system;
          specialArgs = { inherit inputs; };
          modules = [ ./hosts/${host} ];
        };
    in
    {
      # ── NixOS systems ───────────────────────────────────────────────
      nixosConfigurations = {
        surface = mkNixos nixpkgs "surface"; # migrated → nixpkgs 26.05
        navi = mkNixos nixpkgs "navi"; # ThinkPad L450 — draft, keeps existing LUKS/LVM/btrfs
      };

      # ── Home-manager (re-exported from the dotfiles input) ─────────
      homeConfigurations = dotfiles.homeConfigurations;

      # ── deploy-rs nodes ─────────────────────────────────────────────
      deploy.nodes = {
        # kaine: CachyOS (non-NixOS) → deploy its home-manager profile
        kaine = {
          hostname = "192.168.178.139";
          sshUser = "jonaa";
          profiles.home = {
            user = "jonaa";
            path = deployLib.activate.home-manager dotfiles.homeConfigurations."jonaa@kaine";
          };
        };

        # surface: deploying to the machine you're on is risky — leave off until you want it.
        # surface = {
        #   hostname = "localhost";
        #   sshUser = "root";
        #   profiles.system.path = deployLib.activate.nixos self.nixosConfigurations.surface;
        # };

        # navi: NixOS (after the rebuild). Enable once hosts/navi is real.
        # navi = { hostname = "192.168.178.50"; sshUser = "jonaa"; magicRollback = true;
        #   profiles.system.path = deployLib.activate.nixos self.nixosConfigurations.navi; };
      };

      # `nix flake check` runs deploy-rs's schema/health checks
      checks = builtins.mapAttrs (_: lib: lib.deployChecks self.deploy) deploy-rs.lib;
    };
}
