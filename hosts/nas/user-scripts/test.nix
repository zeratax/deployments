# NixOS VM test for ../user-services.nix: the units load in a real lingering user manager, are
# enabled exactly like on UGOS, stay jonaa-only, refuse to start on empty pool mount points, find
# the tools they shell out to, and the atlas-sync watchdog really restarts a wedged service (the
# archive-browser healthcheck moved with the production service: ../tests/archive-browser.nix). The project flakes (`nix develop`) are out of scope:
# they need the network.
#
# checks.x86_64-linux.user-services (tests/default.nix):
#   nix build path:.#checks.x86_64-linux.user-services -L
{
  pkgs,
  # Uniform with the other tests (hosts/nas/tests); nothing here needs the flake inputs.
  inputs ? null,
}:
let
  # media-encoder only needs `docker` to exist on its PATH here.
  fakeDocker = pkgs.writeShellScriptBin "docker" ''echo "fake-docker 1"'';

in
pkgs.testers.runNixOSTest {
  name = "nas-user-services";

  nodes.machine =
    { lib, pkgs, ... }:
    {
      imports = [ ../user-services.nix ];

      virtualisation.docker.package = fakeDocker; # not enabled: only the CLI the units pick up

      # Every unit asserts that /home/jonaa is a mount point (pool2's @home/jonaa inside pool1's /home
      # on the NAS). Here it is the root disk, so make it one (virtualisation.fileSystems: the VM
      # module overrides fileSystems).
      virtualisation.fileSystems."/home/jonaa" = {
        device = "/home/jonaa";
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
      systemd.user.services.home-briefing-backend.serviceConfig.ExecStart =
        lib.mkForce "${pkgs.coreutils}/bin/sleep infinity";
      systemd.user.services.home-briefing-frontend.serviceConfig.ExecStart =
        lib.mkForce "${pkgs.coreutils}/bin/sleep infinity";

      environment.systemPackages = [ pkgs.curl ];
    };

  testScript = builtins.readFile ./test-script.py;
}
