# The "Archive Browser" folder's VM: development of zeratax/archive-browser. Shares: the folder
# ~/archive-browser (the repository, writable); from the vault projects/archive-browser (rw, its AGENTS
# ro). It gets no archive: neither the media, nor the live database, nor the running service, nor any
# other LAN host. The test suite runs on its own temporary data; the internet is for GitHub, Nix, PyPI
# and npm.
import ./vm.nix {
  name = "roam-archive";
  net = 2;
  vcpu = 4;
  mem = 6144; # the strict type check, the test suite and the frontend build
  storeOverlaySize = 24576; # `nix develop` and the flake's checks
  cacheSize = 8192; # uv, npm
  githubRepos = [ "archive-browser" ];

  # Its private half is roam's ~/.ssh/roam-archive on the NAS: the SSH host in Roam signs in with "This
  # machine's SSH setup" and that identity file, so no key has to be copied onto the NAS by hand.
  authorizedKeys = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJQq72G1HaCMcQ8fvumOYTijNDJ2pMSs9Ysxr94hPm9f pi-roam to roam-archive"
  ];

  # Python wheels with native code (numpy) and uv's own Python expect an ordinary Linux.
  guest.programs.nix-ld.enable = true;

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
    ];
}
