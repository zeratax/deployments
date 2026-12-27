# checks.x86_64-linux.sso: ../sso.nix with made-up secrets instead of sops. The script is ./sso.py.
{ pkgs, inputs }:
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
            "authelia-storage-key" = "authelia-storage-for-the-test-0123456789abcdef";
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
