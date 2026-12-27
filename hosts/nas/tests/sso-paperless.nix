# checks.x86_64-linux.sso-paperless: ../sso-paperless.nix, so a real LLDAP, Authelia and Paperless
# behind a Caddy with a test certificate, and made-up secrets. The script is ./sso-paperless.py.
{ pkgs, inputs }:
pkgs.testers.runNixOSTest {
  name = "nas-sso-paperless";
  nodes.nas =
    { config, lib, ... }:
    {
      imports = [
        ../sso-paperless.nix
        ../users.nix # the paperless account
        (import ./sso-common.nix {
          inherit pkgs;
          app = "paperless.abdinghoff.org";
          port = 28981;
        })
        (import ./fake-ha.nix { inherit inputs; }) # nas.notify (onFailure)
      ];
      _module.args.inputs = inputs;
      nas.sso = {
        # Digest of the client secret below.
        oidcClients.paperless.secretDigest = "$pbkdf2-sha512$100000$xcX4vmYQsxbZeXW6IL5Sgg$5sX/7/ICd5cja4GgNpKbfCX4OqEsZvDu7YUNbxMTU4AAIXvr49h4FHgJCRbKIsrPErqifYROY3.G0abq1Tcptg";
        paperless.envFile = "/etc/sso-test/paperless-oidc-env";
      };
      environment.etc."sso-test/paperless-oidc-env".text =
        config.nas.sso.paperless.env "paperless-client-secret-for-the-test";
      environment.etc."sso-link.py".source = ./sso-link.py;

      # As ../caddy.nix sets it on the NAS: one proxy, two addresses.
      services.paperless.settings.PAPERLESS_TRUSTED_PROXIES = lib.mkForce "127.0.0.1,::1";

      # Documents are ./paperless.nix' test: no office conversion here.
      virtualisation.oci-containers.containers = lib.mkForce { };
      services.gotenberg.enable = lib.mkForce false;
      virtualisation.fileSystems = lib.genAttrs [ "/volume1" "/home" "/home/jonaa" ] (_: {
        device = "tmpfs";
        fsType = "tmpfs";
        options = [ "mode=0755" ];
      });
      virtualisation = {
        memorySize = 6144;
        cores = 4;
        diskSize = 8192;
      };
    };
  testScript = builtins.readFile ./sso-paperless.py;
}
