# The "Archive Browser" folder's VM: development of zeratax/archive-browser and of the standalone
# archivers its downloader runs (`backends`). Shares: the folder ~/archive-browser (the repository,
# writable); ~/backends/<repo> (one clone each, writable); from the vault projects/archive-browser (rw,
# its AGENTS ro) and each backend's project notes (rw); ~/archive-db, a daily copy of the live databases
# (ro, ./archive-browser-db.nix). The backends are code only: no cookies or
# sign-ins, and nothing here downloads into the archive. The live archive it reaches only through ./archive-browser-api.nix: item data, tags and notes over
# HTTP, no media and not the live database file; no other LAN host. The test suite runs on its own temporary
# data; the internet is for GitHub, Nix, PyPI and npm.
#
# `archive-dev start` (./archive-dev.sh) runs a checkout on its own copy of the database, at
# https://archive-<port>.dev.internal.abdinghoff.org, ports 5180-5199: LAN and tailnet, behind the login,
# group admin (../caddy.nix, ../sso.nix). Caddy takes its media and thumbnails from the live archive, so
# they show in the browser and never enter the VM.
let
  # The archivers archive-browser's downloader shells out to (its backend/archiver/sources/): repository
  # zeratax/<name>, vault folder projects/<name>. Each has a flake with its dev shell.
  backends = [
    "audiochan"
    "hotaudio"
    "patreon-dl"
    "pawchive"
  ];
  backendDir = "/home/pi/backends";
in
import ./vm.nix {
  name = "roam-archive";
  net = 2; # ../caddy.nix has the address
  vcpu = 4;
  mem = 6144; # the strict type check, the test suite and the frontend build
  storeOverlaySize = 32768; # `nix develop` and the flake's checks; the backends' shells (hotaudio's Chromium)
  cacheSize = 8192; # uv, npm
  githubRepos = [ "archive-browser" ] ++ backends;
  devShells = [
    "/home/pi/archive-browser" # node, ffmpeg, Playwright's browser, …
  ]
  ++ map (b: "${backendDir}/${b}") backends;
  lan = [
    {
      host = "10.77.2.1"; # the NAS's end of this VM's network
      ports = [ 8236 ]; # ./archive-browser-api.nix
    }
  ];

  # Its private half is roam's ~/.ssh/roam-archive on the NAS: the SSH host in Roam signs in with "This
  # machine's SSH setup" and that identity file, so no key has to be copied onto the NAS by hand.
  authorizedKeys = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJQq72G1HaCMcQ8fvumOYTijNDJ2pMSs9Ysxr94hPm9f pi-roam to roam-archive"
  ];

  # Python wheels with native code (numpy) need libstdc++ where an ordinary Linux has it. nix-ld provides
  # that, but only to programs not built by Nix, so uv has to use its own Python, not the Nix one on PATH.
  # uv keeps it in ~/.local/share/uv; ~ is a tmpfs, so that is a link into the cache disk (a .venv in
  # the folder points there).
  guest =
    { pkgs, ... }:
    {
      programs.nix-ld.enable = true;
      environment.etc."uv/uv.toml".text = "python-preference = \"only-managed\"\n";

      environment.systemPackages = [
        (pkgs.writeShellApplication {
          name = "archive-dev";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.curl
            pkgs.util-linux
          ];
          text = builtins.readFile ./archive-dev.sh;
        })
      ];
      networking.firewall.allowedTCPPortRanges = [
        {
          from = 5180;
          to = 5199;
        }
      ];
      users.users.pi.linger = true; # test servers outlive Roam's connection

      # A backend's clone is made at the first boot that lacks it, with this VM's own token (it reaches
      # only githubRepos). Clones that exist are never touched: they hold the agents' work.
      systemd.services.clone-backends = {
        description = "Clone the archive backends that are missing in ${backendDir}";
        wantedBy = [ "multi-user.target" ];
        wants = [ "network-online.target" ];
        after = [
          "network-online.target"
          "systemd-tmpfiles-setup.service"
        ];
        unitConfig.RequiresMountsFor = [ backendDir ];
        path = [
          pkgs.git
          pkgs.jujutsu
        ];
        environment.HOME = "/home/pi";
        serviceConfig = {
          Type = "oneshot";
          User = "pi";
          Group = "pi";
        };
        script = ''
          cd ${backendDir}
          for repo in ${toString backends}; do
            [ ! -e "$repo" ] || continue
            jj git clone --colocate "https://github.com/zeratax/$repo.git" "$repo.cloning" &&
              mv "$repo.cloning" "$repo" ||
              { echo "cloning $repo failed" >&2; rm -rf "$repo.cloning"; }
          done
        '';
      };
    };
  guestTmpfiles = [
    "d /home/pi/.cache/uv-data 0755 pi pi -"
    "d /home/pi/.local 0755 pi pi -"
    "d /home/pi/.local/share 0755 pi pi -"
    "L+ /home/pi/.local/share/uv - - - - /home/pi/.cache/uv-data"
    # Scripts Roam's Automation plugin runs to see whether there is work (gates). ~ is a tmpfs, so they
    # live in the repository.
    "d /home/pi/.agents 0755 pi pi -"
    "L+ /home/pi/.agents/gates - - - - /home/pi/archive-browser/.agents/gates"
  ];

  shares =
    { roamHome, vault }:
    [
      {
        tag = "archive-browser";
        source = "${roamHome}/archive-browser"; # made by pi-roam.nix
        mountPoint = "/home/pi/archive-browser";
        proto = "virtiofs";
      }
      # The vault, as in homeassistant.nix: the project's notes read-write, its AGENTS read-only.
      {
        tag = "atlas-archive";
        source = "${vault}/projects/archive-browser";
        mountPoint = "/home/pi/atlas/projects/archive-browser";
        proto = "virtiofs";
      }
      {
        tag = "atlas-archive-agents";
        source = "${vault}/projects/archive-browser/AGENTS";
        mountPoint = "/home/pi/atlas/projects/archive-browser/AGENTS";
        proto = "virtiofs";
        readOnly = true;
      }
      {
        tag = "archive-backends";
        source = "${roamHome}/archive-backends"; # made by pi-roam.nix
        mountPoint = backendDir;
        proto = "virtiofs";
      }
      {
        tag = "archive-db";
        source = "/var/cache/roam-archive-db"; # ./archive-browser-db.nix
        mountPoint = "/home/pi/archive-db";
        proto = "virtiofs";
        readOnly = true;
      }
    ]
    # Each backend's notes, read-write like the project's own. None has an AGENTS folder.
    ++ map (b: {
      tag = "atlas-${b}";
      source = "${vault}/projects/${b}";
      mountPoint = "/home/pi/atlas/projects/${b}";
      proto = "virtiofs";
    }) backends;
}
