# checks.x86_64-linux.sso-immich: ../sso-immich.nix, so a real LLDAP, Authelia and Immich behind a
# Caddy with a test certificate, and made-up secrets. The script is ./sso-immich.py.
{ pkgs, inputs }:
pkgs.testers.runNixOSTest {
  name = "nas-sso-immich";
  nodes.nas =
    { lib, ... }:
    {
      imports = [
        ../sso-immich.nix
        (import ./sso-common.nix {
          inherit pkgs;
          app = "photos.abdinghoff.org";
          port = 2283;
          appSecrets."immich-oidc-secret" = "immich-client-secret-for-the-test";
        })
        (import ./fake-ha.nix { inherit inputs; }) # nas.notify (onFailure)
      ];
      # Digest of immich-oidc-secret above.
      nas.sso.oidcClients.immich.secretDigest =
        "$pbkdf2-sha512$100000$KN2rcD131NUl6RiXRiTf6g$R7HXUTIRfsL6j4IlhGRTK6wKzWXZIFOOcAjkquhc/mJFZprh6RGy7vf9/3xeruWvBvCyiDsiOALd2waaS.Xl2w";
      environment.etc."sso-login.py".source = ./sso-login.py;

      # What ../immich.nix needs from the NAS (as in ./immich.nix).
      users.groups.admin.gid = 10;
      users.groups.render = { };
      systemd.services.immich-server = {
        requisite = lib.mkForce [ ];
        unitConfig.AssertPathIsMountPoint = lib.mkForce [ ];
        environment.NODE_EXTRA_CA_CERTS = "/etc/sso-test-ca.pem";
      };
      virtualisation = {
        memorySize = 4096;
        cores = 2;
        diskSize = 8192;
      };
    };
  testScript = builtins.readFile ./sso-immich.py;
}
