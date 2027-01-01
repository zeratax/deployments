# The "Archive Browser" folder's VM: development of zeratax/archive-browser. Shares: the folder
# ~/archive-browser (the repository, writable); from the vault projects/archive-browser (rw, its AGENTS
# ro). The live archive it reaches only through ./archive-browser-api.nix: item data, tags and notes over
# HTTP, no media and not the database file; no other LAN host. The test suite runs on its own temporary
# data; the internet is for GitHub, Nix, PyPI and npm.
import ./vm.nix {
  name = "roam-archive";
  net = 2;
  vcpu = 4;
  mem = 6144; # the strict type check, the test suite and the frontend build
  storeOverlaySize = 24576; # `nix develop` and the flake's checks
  cacheSize = 8192; # uv, npm
  githubRepos = [ "archive-browser" ];
  devShells = [ "/home/pi/archive-browser" ]; # node, ffmpeg, Playwright's browser, …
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
  guest = {
    programs.nix-ld.enable = true;
    environment.etc."uv/uv.toml".text = "python-preference = \"only-managed\"\n";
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
    ];
}
