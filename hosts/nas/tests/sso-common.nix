# What the app tests of ../sso.nix share (./sso-immich.nix, ./sso-paperless.nix): made-up secrets, a
# test certificate, and a Caddy in front of Authelia and of the app (`site`: its Caddy site, else a proxy
# to `port`).
#   imports = [ (import ./sso-common.nix { inherit pkgs; app = "photos.abdinghoff.org"; port = 2283; }) ];
{
  pkgs,
  app,
  port ? null,
  site ? "reverse_proxy 127.0.0.1:${toString port}",
  appSecrets ? { },
}:
let
  cert = pkgs.runCommand "sso-cert" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    mkdir $out
    openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj /CN=abdinghoff.org \
      -addext subjectAltName=DNS:auth.abdinghoff.org,DNS:${app} -keyout $out/key.pem -out $out/cert.pem
  '';
  oidcKey = pkgs.runCommand "oidc-key" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out $out
  '';
in
{ lib, ... }:
{
  system.stateVersion = lib.mkForce "26.11"; # selects the postgres major the NAS gets
  time.timeZone = "Europe/Berlin";
  nas.sso = {
    useSops = false;
    secretsDir = "/etc/sso-test";
  };
  environment.etc =
    lib.mapAttrs' (n: text: lib.nameValuePair "sso-test/${n}" { inherit text; }) (
      {
        "lldap-admin-password" = "admin-password-for-the-test";
        "lldap-jwt" = "jwt-secret-for-the-test-0123456789abcdef";
        "lldap-key-seed" = "key-seed-for-the-test-0123456789abcdef";
        "lldap-authelia-password" = "bind-password-for-the-test";
        "authelia-jwt" = "authelia-jwt-for-the-test-0123456789abcdef";
        "authelia-storage-key" = "authelia-storage-for-the-test-0123456789abcdef";
        "authelia-smtp-env" = "AUTHELIA_NOTIFIER_SMTP_ADDRESS=smtp://127.0.0.1:25\n";
        "authelia-oidc-hmac" = "authelia-hmac-for-the-test-0123456789abcdef";
      }
      // appSecrets
    )
    // {
      "sso-test/authelia-oidc-key".source = oidcKey;
      "sso-test-ca.pem".source = "${cert}/cert.pem";
    };

  security.pki.certificateFiles = [ "${cert}/cert.pem" ];
  networking.hosts."127.0.0.1" = [ app ];
  services.caddy = {
    enable = true;
    extraConfig = ''
      https://auth.abdinghoff.org {
        tls ${cert}/cert.pem ${cert}/key.pem
        reverse_proxy 127.0.0.1:9091
      }
      https://${app} {
        tls ${cert}/cert.pem ${cert}/key.pem
        ${site}
      }
    '';
  };
  environment.systemPackages = [
    pkgs.curl
    pkgs.jq
    pkgs.lldap
    (pkgs.python3.withPackages (p: [ p.requests ]))
  ];
}
