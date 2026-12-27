# checks.x86_64-linux.sso-immich: ../sso-immich.nix, so a real LLDAP, Authelia and Immich behind a
# Caddy with a test certificate, and made-up secrets. The script is ./sso-immich.py.
{ pkgs, inputs }:
let
  cert = pkgs.runCommand "sso-cert" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    mkdir $out
    openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj /CN=abdinghoff.org \
      -addext subjectAltName=DNS:auth.abdinghoff.org,DNS:photos.abdinghoff.org \
      -keyout $out/key.pem -out $out/cert.pem
  '';
  oidcKey = pkgs.runCommand "oidc-key" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out $out
  '';
in
pkgs.testers.runNixOSTest {
  name = "nas-sso-immich";
  nodes.nas =
    { lib, pkgs, ... }:
    {
      imports = [
        ../sso-immich.nix
        (import ./fake-ha.nix { inherit inputs; }) # nas.notify (onFailure)
      ];
      system.stateVersion = lib.mkForce "26.11"; # selects the postgres major the NAS gets
      time.timeZone = "Europe/Berlin";
      nas.sso = {
        useSops = false;
        secretsDir = "/etc/sso-test";
        # Digest of immich-oidc-secret below.
        oidcClients.immich.secretDigest = "$pbkdf2-sha512$100000$KN2rcD131NUl6RiXRiTf6g$R7HXUTIRfsL6j4IlhGRTK6wKzWXZIFOOcAjkquhc/mJFZprh6RGy7vf9/3xeruWvBvCyiDsiOALd2waaS.Xl2w";
      };
      environment.etc =
        lib.mapAttrs' (n: text: lib.nameValuePair "sso-test/${n}" { inherit text; }) {
          "lldap-admin-password" = "admin-password-for-the-test";
          "lldap-jwt" = "jwt-secret-for-the-test-0123456789abcdef";
          "lldap-key-seed" = "key-seed-for-the-test-0123456789abcdef";
          "lldap-authelia-password" = "bind-password-for-the-test";
          "authelia-jwt" = "authelia-jwt-for-the-test-0123456789abcdef";
          "authelia-storage-key" = "authelia-storage-for-the-test-0123456789abcdef";
          "authelia-smtp-env" = "AUTHELIA_NOTIFIER_SMTP_ADDRESS=smtp://127.0.0.1:25\n";
          "authelia-oidc-hmac" = "authelia-hmac-for-the-test-0123456789abcdef";
          "immich-oidc-secret" = "immich-client-secret-for-the-test";
        }
        // {
          "sso-test/authelia-oidc-key".source = oidcKey;
          "sso-login.py".source = ./sso-login.py;
        };

      security.pki.certificateFiles = [ "${cert}/cert.pem" ];
      networking.hosts."127.0.0.1" = [ "photos.abdinghoff.org" ];
      services.caddy = {
        enable = true;
        extraConfig = ''
          https://auth.abdinghoff.org {
            tls ${cert}/cert.pem ${cert}/key.pem
            reverse_proxy 127.0.0.1:9091
          }
          https://photos.abdinghoff.org {
            tls ${cert}/cert.pem ${cert}/key.pem
            reverse_proxy 127.0.0.1:2283
          }
        '';
      };

      # What ../immich.nix needs from the NAS (as in ./immich.nix).
      users.groups.admin.gid = 10;
      users.groups.render = { };
      systemd.services.immich-server = {
        requisite = lib.mkForce [ ];
        unitConfig.AssertPathIsMountPoint = lib.mkForce [ ];
        environment.NODE_EXTRA_CA_CERTS = "${cert}/cert.pem";
      };
      virtualisation = {
        memorySize = 4096;
        cores = 2;
        diskSize = 8192;
      };
      environment.systemPackages = [
        pkgs.curl
        pkgs.jq
        pkgs.lldap
        (pkgs.python3.withPackages (p: [ p.requests ]))
      ];
    };
  testScript = builtins.readFile ./sso-immich.py;
}
