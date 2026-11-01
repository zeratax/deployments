# NixOS VM test for ../user-services.nix: the units load in a real lingering user manager, are
# enabled exactly like on UGOS, stay jonaa-only, refuse to start on empty pool mount points, find
# the tools they shell out to, and the two ported watchdogs (archive-browser healthcheck,
# atlas-sync) really restart a wedged service. The project flakes (`nix develop`) are out of scope:
# they need the network.
#
# Build alone:  nix build --impure --expr '
#   let flake = builtins.getFlake "path:${toString ./.}";   # from the repo root
#       pkgs = import flake.inputs.nixpkgs-unstable { system = "x86_64-linux"; config.allowUnfree = true; };
#   in import ./hosts/nas/user-scripts/test.nix { inherit pkgs; inputs = flake.inputs; }'
# Wire into checks: `user-services = import ../user-scripts/test.nix { inherit pkgs inputs; };`
{
  pkgs,
  # Uniform with the other tests (hosts/nas/tests); nothing here needs the flake inputs.
  inputs ? null,
}:
let
  # media-encoder only needs `docker` to exist on its PATH here.
  fakeDocker = pkgs.writeShellScriptBin "docker" ''echo "fake-docker 1"'';

  # Stands in for the uvicorn backend on :8234. Healthy: answers every request with 200. With
  # ~/wedge present it keeps LISTENING but never accept()s: the kernel completes the TCP handshake
  # and nobody answers, which is exactly the wedge the healthcheck exists for.
  fakeBackend = pkgs.writeText "fake-backend.py" ''
    import os, socket, time
    s = socket.socket()
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("0.0.0.0", 8234))
    s.listen(16)
    s.settimeout(0.5)
    flag = os.path.expanduser("~/wedge")
    while True:
        if os.path.exists(flag):
            time.sleep(0.5)
            continue
        try:
            c, _ = s.accept()
        except socket.timeout:
            continue
        c.recv(4096)
        c.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
        c.close()
  '';
in
pkgs.testers.runNixOSTest {
  name = "nas-user-services";

  nodes.machine =
    { lib, pkgs, ... }:
    {
      imports = [ ../user-services.nix ];

      virtualisation.docker.package = fakeDocker; # not enabled: only the CLI the units pick up

      # Every unit asserts that /home is a mount point (pool1 @home on the NAS). Here it is the
      # root disk, so make it one (virtualisation.fileSystems: the VM module overrides fileSystems).
      virtualisation.fileSystems."/home" = {
        device = "/home";
        fsType = "none";
        options = [ "bind" ];
      };

      # The real users come from users.nix; linger makes the managers start at boot like on the NAS.
      users.users.jonaa = {
        isNormalUser = true;
        uid = 1000;
        linger = true;
      };
      users.users.ingo = {
        isNormalUser = true;
        uid = 1001;
        linger = true;
      };

      # The dev servers would run `nix develop` on project flakes that do not exist here.
      systemd.user.services.archive-browser-backend.serviceConfig.ExecStart =
        lib.mkForce "${pkgs.python3}/bin/python3 ${fakeBackend}";
      systemd.user.services.archive-browser-frontend.serviceConfig.ExecStart =
        lib.mkForce "${pkgs.coreutils}/bin/sleep infinity";
      systemd.user.services.home-briefing-backend.serviceConfig.ExecStart =
        lib.mkForce "${pkgs.coreutils}/bin/sleep infinity";
      systemd.user.services.home-briefing-frontend.serviceConfig.ExecStart =
        lib.mkForce "${pkgs.coreutils}/bin/sleep infinity";

      environment.systemPackages = [ pkgs.curl ];
    };

  testScript = builtins.readFile ./test-script.py;
}
