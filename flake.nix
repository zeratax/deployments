{
  description = "Personal infrastructure — NixOS + home-manager, deployed with deploy-rs";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
    nixpkgs-unstable.url = "github:NixOS/nixpkgs/nixos-unstable";
    # The NAS's own nixos-unstable (its system, dry-run image and VM tests), locked on its own:
    # NAS updates (`nix flake update nixpkgs-nas`) must not drag navi's/surface's unstable
    # overlay along, and bumping those must not move the NAS. Same branch, separate pin.
    nixpkgs-nas.url = "github:NixOS/nixpkgs/nixos-unstable";
    # Only the Gotenberg 8 recipe (hosts/nas/paperless.nix), built with nixpkgs-nas: Gotenberg 9
    # renamed the `pdfa` form field Paperless 3.5 still sends. Drop once Paperless speaks 9.
    nixpkgs-gotenberg8 = {
      url = "github:NixOS/nixpkgs/f4a03c008967841f2a0b3cb7c436fc6fc31671f6";
      flake = false;
    };
    # Immich 4, package and NixOS module (hosts/nas/immich.nix), before nixpkgs-nas has it: a
    # nixos-unstable-small commit, so Hydra has built it. Drop once nixpkgs-nas reaches 4.x.
    nixpkgs-immich = {
      url = "github:NixOS/nixpkgs/ffe81c1c3387509a8f9d2062a62847df3b723caf";
      flake = false;
    };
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

    # archive-browser: its flake provides the package + nixosModules.default (services.archive-browser,
    # used by hosts/nas). PRIVATE repo, hence ssh. Deliberately keeps its OWN nixpkgs lock (it is tested
    # against that one); do not add `follows`.
    archive-browser.url = "git+ssh://git@github.com/zeratax/archive-browser";
    # media-vote: package + nixosModules.default (services.media-vote, used by hosts/nas/media-vote.nix).
    # Follows the NAS's nixpkgs: it runs only there, and its python deps come from that set.
    media-vote = {
      url = "github:zeratax/media-vote";
      inputs.nixpkgs.follows = "nixpkgs-nas";
    };

    # Determinate Nix (determinate-nixd + FlakeHub Cache), same pattern as nixos-config; NAS only
    # for now. No `follows` on nixpkgs: Determinate says that causes FlakeHub Cache misses.
    determinate.url = "https://flakehub.com/f/DeterminateSystems/determinate/*";
    # microvm.nix: the VMs Pi Roam's folders work in (hosts/nas/roam-vms.nix). NAS only.
    microvm = {
      url = "github:microvm-nix/microvm.nix";
      inputs.nixpkgs.follows = "nixpkgs-nas";
    };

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
    {
      self,
      nixpkgs,
      deploy-rs,
      dotfiles,
      ...
    }@inputs:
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

      # The NAS tracks nixos-unstable (→ 26.11 once released): 26.05 would downgrade
      # Jellyfin/Immich/Paperless below the versions whose DB migrations already ran.
      # Its own input (nixpkgs-nas), not nixpkgs-unstable: see the input's comment.
      nasPkgs = import inputs.nixpkgs-nas {
        inherit system;
        config.allowUnfree = true;
        overlays = [ (import ./pkgs/overlay.nix) ];
      };
      nasTests = import ./hosts/nas/tests {
        pkgs = nasPkgs;
        inherit inputs;
      };
    in
    {
      # ── NixOS systems ───────────────────────────────────────────────
      nixosConfigurations = {
        surface = mkNixos nixpkgs "surface"; # migrated → nixpkgs 26.05
        navi = mkNixos nixpkgs "navi"; # ThinkPad L450 — draft, keeps existing LUKS/LVM/btrfs
        nas = mkNixos inputs.nixpkgs-nas "nas"; # UGREEN DXP8800 Plus, see hosts/nas/README.md
        # RAM-only kexec image for the read-only dry run on the real disks (hosts/nas/dryrun).
        nas-dryrun = mkNixos inputs.nixpkgs-nas "nas/dryrun";
        # RAM-only kexec image for the phase-4 cutover (hosts/nas/installer): installs `nas`.
        nas-installer = mkNixos inputs.nixpkgs-nas "nas/installer";
      };

      packages.${system} = {
        inherit (nasPkgs) ugreen-btrfs-progs;
        nas-dryrun-kexec = self.nixosConfigurations.nas-dryrun.config.system.build.dryrunTree;
        nas-installer-kexec = self.nixosConfigurations.nas-installer.config.system.build.installerTree;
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

        # nas: enable only after the phase-4 install (hosts/nas/README.md). Until then the
        # box still runs UGOS and a deploy would have nothing to activate.
        # nas = { hostname = "192.168.178.161"; sshUser = "root"; magicRollback = true;
        #   profiles.system.path = deployLib.activate.nixos self.nixosConfigurations.nas; };
      };

      # `nix flake check` runs deploy-rs's schema/health checks, plus the NAS VM tests.
      checks = nixpkgs.lib.recursiveUpdate (builtins.mapAttrs (
        _: lib: lib.deployChecks self.deploy
      ) deploy-rs.lib) { ${system} = nasTests; };
    };
}
