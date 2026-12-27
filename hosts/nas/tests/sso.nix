# checks.x86_64-linux.sso: ../sso.nix with made-up secrets instead of sops. The script is ./sso.py.
{ pkgs, inputs }:
let
  mailCert = pkgs.runCommand "mail-cert" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    mkdir $out
    openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj /CN=mail.test \
      -addext subjectAltName=DNS:mail.test -keyout $out/key.pem -out $out/cert.pem
  '';
in
pkgs.testers.runNixOSTest {
  name = "nas-sso";
  nodes.nas =
    { lib, pkgs, ... }:
    {
      imports = [
        ../sso.nix
        (import ./fake-ha.nix { inherit inputs; }) # nas.notify (onFailure)
      ];
      nas.sso = {
        useSops = false;
        secretsDir = "/etc/sso-test";
      };
      environment.etc =
        lib.mapAttrs'
          (
            n: text:
            lib.nameValuePair "sso-test/${n}" {
              inherit text;
              mode = "0400";
            }
          )
          {
            "lldap-admin-password" = "admin-password-for-the-test";
            "lldap-jwt" = "jwt-secret-for-the-test-0123456789abcdef";
            "lldap-key-seed" = "key-seed-for-the-test-0123456789abcdef";
            "lldap-authelia-password" = "bind-password-for-the-test";
            "authelia-jwt" = "authelia-jwt-for-the-test-0123456789abcdef";
            "authelia-smtp-env" = ''
              AUTHELIA_NOTIFIER_SMTP_ADDRESS=submissions://mail.test:465
              AUTHELIA_NOTIFIER_SMTP_USERNAME=mailbox@example.org
              AUTHELIA_NOTIFIER_SMTP_PASSWORD=smtp-password-for-the-test
            '';
            "authelia-storage-key" = "authelia-storage-for-the-test-0123456789abcdef";
          };
      # A mail server that wants TLS and a login, and shows on :8025 what it got.
      networking.hosts."127.0.0.1" = [ "mail.test" ];
      security.pki.certificateFiles = [ "${mailCert}/cert.pem" ];
      systemd.services.mailpit = {
        wantedBy = [ "multi-user.target" ];
        before = [ "authelia-main.service" ];
        serviceConfig.ExecStart = "${pkgs.mailpit}/bin/mailpit --smtp 127.0.0.1:465 --listen 127.0.0.1:8025 --smtp-tls-cert ${mailCert}/cert.pem --smtp-tls-key ${mailCert}/key.pem --smtp-require-tls --smtp-auth-file ${pkgs.writeText "auth" "mailbox@example.org:smtp-password-for-the-test"}";
      };
      environment.systemPackages = [
        pkgs.curl
        pkgs.jq
        pkgs.openldap
        pkgs.lldap
        pkgs.iproute2
      ];
      virtualisation.memorySize = 2048;
    };
  testScript = builtins.readFile ./sso.py;
}
