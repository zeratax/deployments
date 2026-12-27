# roam/vm.nix with a VM that hangs at its start, before its sshd: it is killed and started again, its console is
# kept for Roam, 3 in a row give one push and then slower tries, and a VM that works is left alone. The VM
# itself is a stand-in; the units around it are the real ones, with shorter times.
{ pkgs }:
pkgs.testers.runNixOSTest {
  name = "roam-vm-hung";
  nodes.nas = {
    imports = [ ./roam-vm-stand-in.nix ];
    environment.systemPackages = [ pkgs.socat ];
    users.users.roam = {
      isSystemUser = true;
      group = "roam";
    };
  };
  testScript = ''
    ask = "socat -u TCP:127.0.0.1:2209 - | head -n 1"
    kills = "journalctl -b -u roam-test-ssh.service | grep -c 'killing it for a new start' || true"

    def killed():
        return int(nas.succeed(kills))

    nas.wait_for_unit("multi-user.target")

    with subtest("a start that hangs once"):
        nas.succeed("echo 1 >/run/hangs")
        nas.wait_until_succeeds(f"{ask} | grep -x one", timeout=60)
        assert killed() == 1, killed()
        nas.succeed("runuser -u roam -- grep 'the console of a hung start' /run/roam-vm-hung/roam-test.log")
        nas.fail("runuser -u nobody -- cat /run/roam-vm-hung/roam-test.log")
        nas.fail("test -e /run/roam-vm-hung/roam-test.count")
        nas.fail("test -e /run/pushes")

    with subtest("a VM that works is left alone"):
        vm = nas.succeed("systemctl show -p InvocationID --value microvm@roam-test.service")
        nas.sleep(15)
        nas.succeed(f"{ask} | grep -x one")
        assert vm == nas.succeed("systemctl show -p InvocationID --value microvm@roam-test.service")

    with subtest("starts that keep hanging: 3 kills, one push, then slower"):
        nas.succeed("systemctl stop roam-test-ssh.service", "systemctl kill --kill-whom=main microvm@roam-test.service")
        nas.wait_until_fails("systemctl is-active microvm@roam-test.service", timeout=30)
        nas.succeed("echo 4 >/run/hangs")
        nas.succeed("systemd-run --unit=roam-knocks -p Environment=PATH=/run/current-system/sw/bin "
                    "/run/current-system/sw/bin/bash -c 'while :; do socat -u TCP:127.0.0.1:2209 -; sleep 0.1; done'")
        nas.wait_until_succeeds("test -e /run/pushes", timeout=90)
        assert killed() == 4, killed()
        nas.sleep(25)
        assert killed() == 4, "it didn't slow down"
        # retrySeconds later it tries again, and that start works.
        nas.wait_until_succeeds("systemctl is-active roam-test-ssh.service", timeout=60)
        assert killed() == 5, killed()
        nas.succeed("test $(wc -l </run/pushes) = 1", "grep 'VM roam-test hangs at start' /run/pushes")
        nas.fail("test -e /run/roam-vm-hung/roam-test.count")

    with subtest("a VM somebody stops is not started again"):
        nas.succeed("systemctl stop roam-knocks")
        nas.succeed("systemctl stop roam-test-ssh.socket microvm@roam-test.service")
        nas.sleep(12)
        nas.fail("systemctl is-active microvm@roam-test.service")
        assert killed() == 5, killed()
  '';
}
