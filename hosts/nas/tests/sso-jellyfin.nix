# checks.x86_64-linux.sso-jellyfin: ../sso-jellyfin.nix, so a real LLDAP, Authelia and Jellyfin with the
# SSO plugin behind a Caddy with a test certificate, made-up secrets, and Chromium as the browser. The
# script is ./sso-jellyfin.py. Its pictures of the login page end up in the test's output.
{ pkgs, inputs }:
pkgs.testers.runNixOSTest {
  name = "nas-sso-jellyfin";
  nodes.nas =
    { lib, ... }:
    {
      imports = [
        ../sso-jellyfin.nix
        (import ./sso-common.nix {
          inherit pkgs;
          app = "media.dmnd.sh";
          port = 8096;
          appSecrets."jellyfin-oidc-secret" = "jellyfin-client-secret-for-the-test";
        })
        (import ./fake-ha.nix { inherit inputs; }) # nas.notify (onFailure)
      ];
      # Digest of jellyfin-oidc-secret above.
      nas.sso.oidcClients.jellyfin.secretDigest =
        "$pbkdf2-sha512$100000$Wh3dbsZnmCtdAt8xHJ7e.g$Nef4ZfhynBhoqSOaNnH599awg9Kus2EuryubR0bHsFmb/Ns3FI9P4dl7DLt.ZK.t9sE0.AviSxraSf435e0TKQ";
      environment.etc."sso-browser.py".source = ./sso-browser.py;
      environment.sessionVariables = {
        PLAYWRIGHT_BROWSERS_PATH = pkgs.playwright-driver.browsers;
        PLAYWRIGHT_SKIP_VALIDATE_HOST_REQUIREMENTS = "true";
      };
      environment.systemPackages = [
        (lib.hiPrio (
          pkgs.python3.withPackages (p: [
            p.requests
            p.playwright
          ])
        ))
      ];
      fonts.packages = [ pkgs.noto-fonts ];

      # What ../jellyfin.nix needs from the NAS (as in ./jellyfin.nix).
      users.groups.admin.gid = 10;
      users.groups.render = { };
      virtualisation = {
        fileSystems = lib.genAttrs [ "/volume1" "/volume2" ] (_: {
          device = "tmpfs";
          fsType = "tmpfs";
          options = [
            "mode=0755"
            "size=6G" # Jellyfin wants 2 GB free
          ];
        });
        memorySize = 4096;
        cores = 4;
        diskSize = 4096;
      };
    };
  testScript = builtins.readFile ./sso-jellyfin.py;
}
