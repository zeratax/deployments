# roam/vm.nix across a deploy: a changed VM restarts while Roam keeps knocking on its SSH socket. The
# switch must succeed, and the VM must come up as the new version. The VM itself is a stand-in; the units
# around it are the real ones.
{ pkgs }:
let
  standIn = ./roam-vm-stand-in.nix;
in
pkgs.testers.runNixOSTest {
  name = "roam-vm-switch";
  nodes.nas = {
    imports = [ standIn ];
    environment.systemPackages = [ pkgs.socat ];
    system.switch.enable = true;
    specialisation.two.configuration.version = "two";
  };
  testScript = ''
    nas.wait_for_unit("multi-user.target")
    ask = "socat -u TCP:127.0.0.1:2209 - | head -n 1"
    nas.wait_until_succeeds(f"{ask} | grep -x one", timeout=60)
    # Roam: reconnects as soon as its connection is gone.
    nas.succeed("systemd-run --unit=roam-knocks -p Environment=PATH=/run/current-system/sw/bin "
                "/run/current-system/sw/bin/bash -c 'while :; do socat -u TCP:127.0.0.1:2209 -; sleep 0.1; done'")
    nas.sleep(1)
    rc, out = nas.execute("/run/current-system/specialisation/two/bin/switch-to-configuration test 2>&1", timeout=200)
    print("SWITCH", rc, out)
    assert rc == 0, "the switch failed"
    nas.wait_until_succeeds(f"{ask} | grep -x two", timeout=60)
    # Not only the exit code: the switch sees a proxy that failed meanwhile only if it looks in time.
    nas.fail("journalctl -b -u roam-test-ssh.service -u microvm@roam-test.service | grep -E 'Failed with|no shares'")

    # An idle VM powers itself off: the socket stays open for the next connection.
    nas.succeed("systemctl stop roam-knocks")
    nas.succeed("systemctl kill --kill-whom=main microvm@roam-test.service")
    nas.wait_until_fails("systemctl is-active microvm@roam-test.service", timeout=30)
    nas.succeed("systemctl is-active roam-test-ssh.socket")

    # And that connection gets through at the first try: nothing of the last run is in the new one's way.
    # (Right after the VM is off, so while its shares' daemons may still be stopping.)
    nas.wait_until_succeeds("systemctl show -p ActiveState --value microvm@roam-test.service | grep -x inactive", timeout=30)
    since = nas.succeed("date '+%F %T'").strip()
    nas.succeed(f"{ask} | grep -x two", timeout=60)
    nas.fail(f"journalctl -b --since '{since}' -u microvm@roam-test.service | grep -E 'Failed with|no shares'")
  '';
}
