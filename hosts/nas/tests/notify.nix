# checks.x86_64-linux.notify: notify.nix end to end, and fans.nix's alert from inside its sandbox.
#   - nas-notify returns at once and the push still arrives when Home Assistant is unreachable
#     for a while (its own transient unit, after network-online, retrying)
#   - a message reaches Home Assistant exactly as sent ($ and % included), and the token shows up
#     in no command line, environment or journal
#   - the fan daemon (no network, no capabilities, AF_UNIX only) pushes its fail-safe alert through
#     systemd-run: a VM has no IT8613E, so it finds no it87 device, says so once, and a restarted
#     daemon remembers the hour
# The test script itself is ./notify.py.
{ pkgs, inputs }:
pkgs.testers.runNixOSTest {
  name = "nas-notify";

  nodes.machine = {
    imports = [
      (import ./fake-ha.nix { inherit inputs; })
      ../fans.nix
    ];
    virtualisation.memorySize = 1024;
  };

  testScript = builtins.readFile ./notify.py;
}
