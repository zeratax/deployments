# checks.x86_64-linux.sso-passkey: ../sso.nix with Chromium and a virtual passkey (CDP's WebAuthn): adding
# one with a mailed code, and logging in with it on the page itself and on the way into an app. The app is
# a client of its own whose return address only answers "ok". The script is ./sso-passkey.py.
{ pkgs, inputs }:
let
  mailCert = pkgs.runCommand "mail-cert" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    mkdir $out
    openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj /CN=mail.test \
      -addext subjectAltName=DNS:mail.test -keyout $out/key.pem -out $out/cert.pem
  '';
in
pkgs.testers.runNixOSTest {
  name = "nas-sso-passkey";
  nodes.nas =
    { lib, ... }:
    {
      imports = [
        ../sso.nix
        (import ./sso-common.nix {
          inherit pkgs;
          app = "app.abdinghoff.org";
          port = 8080;
        })
        (import ./fake-ha.nix { inherit inputs; }) # nas.notify (onFailure)
      ];
      nas.sso.oidcClients.app = {
        group = "photos";
        settings = {
          client_name = "App";
          redirect_uris = [ "https://app.abdinghoff.org/callback" ];
          scopes = [
            "openid"
            "profile"
          ];
        };
      };
      services.caddy.virtualHosts.":8080".extraConfig = "respond ok";

      environment.etc."sso-test/authelia-smtp-env".text = lib.mkForce ''
        AUTHELIA_NOTIFIER_SMTP_ADDRESS=submissions://mail.test:465
        AUTHELIA_NOTIFIER_SMTP_USERNAME=mailbox@example.org
        AUTHELIA_NOTIFIER_SMTP_PASSWORD=smtp-password-for-the-test
      '';
      networking.hosts."127.0.0.1" = [ "mail.test" ];
      security.pki.certificateFiles = [ "${mailCert}/cert.pem" ];
      systemd.services.mailpit = {
        wantedBy = [ "multi-user.target" ];
        before = [ "authelia-main.service" ];
        serviceConfig.ExecStart = "${pkgs.mailpit}/bin/mailpit --smtp 127.0.0.1:465 --listen 127.0.0.1:8025 --smtp-tls-cert ${mailCert}/cert.pem --smtp-tls-key ${mailCert}/key.pem --smtp-require-tls --smtp-auth-accept-any";
      };

      environment.etc."sso-passkey-browser.py".source = ./sso-passkey-browser.py;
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
      virtualisation = {
        memorySize = 3072;
        cores = 2;
      };
    };
  testScript = builtins.readFile ./sso-passkey.py;
}
