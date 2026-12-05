# Test-only: notify.nix in a VM. The VM cannot decrypt sops (no NAS host key), so the secrets stay
# declared (the build still checks them against secrets/nas.yaml) but their activation is skipped,
# and nas.notify talks to a stand-in for Home Assistant's notify API that appends every POST as
# one JSON line to /var/lib/fake-ha/requests.jsonl. Used by every VM test whose modules report
# through nas.notify (tests/base.nix, docker-test.nix, backup/test.nix):
#   imports = [ (import ./tests/fake-ha.nix { inherit inputs; }) ];
{ inputs }:
{ lib, pkgs, ... }:
let
  fakeHa = pkgs.writeText "fake-ha.py" ''
    import http.server
    import json


    class Handler(http.server.BaseHTTPRequestHandler):
        def do_POST(self):
            body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
            entry = {
                "path": self.path,
                "auth": self.headers.get("Authorization"),
                "body": json.loads(body),
            }
            with open("/var/lib/fake-ha/requests.jsonl", "a") as log:
                log.write(json.dumps(entry) + "\n")
            self.send_response(200)
            self.end_headers()

        def log_message(self, *args):
            pass


    http.server.HTTPServer(("127.0.0.1", 18123), Handler).serve_forever()
  '';
in
{
  imports = [
    inputs.sops-nix.nixosModules.sops
    ../notify.nix
  ];

  system.activationScripts.setupSecretsForUsers = lib.mkForce "";
  system.activationScripts.setupSecrets = lib.mkForce "";
  # sops-nix asserts that some key source is configured; nothing ever reads it here.
  sops.age.keyFile = lib.mkDefault "/run/no-sops-key-in-vm-tests";

  nas.notify = {
    urlFile = "/etc/fake-ha/url";
    tokenFile = "/etc/fake-ha/token";
    targetFile = "/etc/fake-ha/target";
  };
  environment.etc = {
    "fake-ha/url".text = "http://127.0.0.1:18123/"; # not 8123: the edge (caddy.nix) listens there
    "fake-ha/token".text = "test-token\n";
    "fake-ha/target".text = "mobile_app_test\n";
  };
  # Up before anything can send (mdadm's DegradedArray comes early in stage 2).
  systemd.services.fake-ha = {
    description = "Fake Home Assistant notify API";
    wantedBy = [ "sysinit.target" ];
    before = [
      "sysinit.target"
      "mdmonitor.service"
    ];
    unitConfig.DefaultDependencies = false;
    serviceConfig = {
      ExecStart = "${pkgs.python3}/bin/python3 ${fakeHa}";
      StateDirectory = "fake-ha";
    };
  };
}
