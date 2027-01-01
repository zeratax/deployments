# nas — UGREEN DXP8800 Plus, NixOS (nixos-unstable, flake input nixpkgs-nas). Facts and
# decisions: ./README.md. VM tests: ./TESTS.md.
#
# Step A (cutover): the OS changes, every container keeps running unchanged on the same
# docker data-root. Step B (later): services move to native modules one at a time.
{ inputs, ... }:
{
  imports = [
    inputs.disko.nixosModules.disko
    inputs.sops-nix.nixosModules.sops
    # Determinate Nix: determinate-nixd owns /etc/nix/nix.conf, our nix.settings land in the
    # included nix.custom.conf. FlakeHub Cache becomes a substituter once root has run
    # `determinate-nixd login` (done by hand; the token never goes into this repo).
    inputs.determinate.nixosModules.default
    ./notify.nix # push alerts via Home Assistant; the modules that use it import it as well
    ./base.nix
    ./nix-limits.nix # what Nix builds may take (CPU, memory, processes)
    ./hardware.nix # imports ./fans.nix
    ./disko.nix
    ./storage.nix
    ./users.nix
    ./network.nix
    ./ssh.nix
    ./samba.nix
    ./recycle.nix # #recycle retention for samba.nix's shares
    ./ups.nix
    ./docker.nix
    ./backup
    ./user-services.nix
    ./pi-roam-vault.nix # the atlas vault for Pi Roam (idmapped mount: ~/atlas, read-write)
    ./pi-roam.nix # Pi Roam, native (roam.abdinghoff.org -> 127.0.0.1:8801, user roam)
    ./roam-vms.nix # VMs Pi Roam's folders work in (microvm.nix; one file each in roam/)
    ./roam-kaine.nix # Pi Roam's SSH host for kaine (GPU), woken on connect: 127.0.0.1:2290
    ./security-watch-sync.nix # merged security-watch PRs into the live checkout
    ./security-watch-scan.nix # a security scan when the Security Watch folder's VM asks for one
    ./home-briefing-sync.nix # merged home-briefing PRs into the live checkout
    ./immich.nix # native Immich (IMMICH-CUTOVER.md)
    ./paperless.nix # native Paperless (PAPERLESS-CUTOVER.md)
    ./jellyfin.nix # native Jellyfin, held back until `jellyfin-cutover window`
    ./jellystat.nix # native Jellystat (cutover steps in the file)
    ./tailscale.nix # native tailscale, TUN (cutover steps in the file)
    ./ddns.nix # A/AAAA for dmnd.sh + abdinghoff.org, replacing the hetzner_ddns containers
    ./archive-browser.nix # production archive-browser (module from the archive-browser flake)
    ./media-vote.nix # vote.dmnd.sh: ratings, deletion candidates, Leaving soon (dry run)
    ./caddy.nix # the edge, replacing the Traefik container (CADDY-CUTOVER.md)
    ./crowdsec.nix
    ./sso.nix # LLDAP + Authelia: auth.abdinghoff.org (one account per person)
    ./sso-immich.nix
    ./dashboard.nix # nas.internal.abdinghoff.org: health, restarts, traffic map (LAN and tailnet)
    ./dashboard-services.nix # what it lists and may restart
    ./sso-paperless.nix
    ./sso-jellyfin.nix
    ./cutover.nix # ownership list, first-boot units and helper (installer RUNBOOK)
    ./auto-deploy.nix # pull deploys from FlakeHub (AUTO-DEPLOY.md)
    ./auto-deploy-github.nix # the deployer's GitHub App token (deployments: write on this repo)
  ];

  # Production certs (staging issued 7/8 on 12-05); HSTS one day while the new edge settles (Jona, 12-05).
  nas.caddy.acme.staging = false;
  nas.caddy.hstsMaxAge = 86400;
  # Pull deploys (AUTO-DEPLOY.md): every merge to main goes live by its lane (window, asap, now).
  # `action = "dry-activate"` makes the deployer only report what it would do.
  nas.autoDeploy.enable = true;
  nas.autoDeploy.action = "switch";

  nixpkgs.overlays = [ (import ../../pkgs/overlay.nix) ];
  nixpkgs.config.allowUnfree = true;

  networking.hostName = "nas";
  system.stateVersion = "26.11";
}
