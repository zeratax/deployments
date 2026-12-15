# checks.x86_64-linux.archive-browser: the archive-browser flake's NixOS module (services.archive-browser,
# enabled for the NAS in ../archive-browser.nix) on a tiny fake archive: backend, UI (caddy), proxy,
# SPA fallback, nothing on 80/443, the timers and oneshots, and the healthcheck restarting a really
# wedged backend. The test script is ./archive-browser.py.
{ pkgs, inputs }:
pkgs.testers.runNixOSTest {
  name = "nas-archive-browser";

  nodes.machine =
    { pkgs, ... }:
    {
      imports = [ inputs.archive-browser.nixosModules.default ];

      # The NAS has jonaa:admin; ids do not matter here.
      users.users.jonaa = {
        isNormalUser = true;
        uid = 1000;
        group = "admin";
      };
      users.groups.admin.gid = 10;

      services.archive-browser = {
        enable = true;
        user = "jonaa";
        group = "admin";
        # As ../archive-browser.nix, but the real jellyfin-ffmpeg is only a bigger closure here.
        ffmpegPackage = pkgs.ffmpeg-headless;
        # The NAS asserts /home/jonaa /volume1 /volume2 are mount points; a VM has none of them.
        requiredMounts = [ ];
        environment = {
          ARCHIVE_DB_PATH = "/var/lib/ab-test/archive.db";
          ARCHIVE_ARCHIVER_DB_PATH = "/var/lib/ab-test/archiver.db";
          ARCHIVE_MEDIA_ROOT = "/var/lib/ab-test/media";
          ARCHIVE_THUMB_DIR = "/var/lib/ab-test/thumbs";
        };
      };

      systemd.tmpfiles.rules = [
        "d /var/lib/ab-test 0755 jonaa admin -"
        "d /var/lib/ab-test/media 0755 jonaa admin -"
        "d /var/lib/ab-test/thumbs 0755 jonaa admin -"
        "f /var/lib/ab-test/media/hello.txt 0644 jonaa admin - hello from the archive"
      ];

      # Stands in for Traefik: it owns 80/443 on the NAS, and the UI must not touch them.
      systemd.services.fake-traefik = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 -m http.server 80 --bind 0.0.0.0";
      };

      environment.systemPackages = [ pkgs.curl ];
      virtualisation.memorySize = 2048;
    };

  testScript = builtins.readFile ./archive-browser.py;
}
