# roam/vm.nix across a deploy: a changed VM restarts while Roam keeps knocking on its SSH socket. The
# switch must succeed, and the VM must come up as the new version. The VM itself is a stand-in (a
# service that takes a moment to stop, and an sshd that says its version); the units around
# it are the real ones.
{ pkgs }:
let
  standIn =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      inherit (config) version;
    in
    {
      imports = [
        (import ../roam/vm.nix {
          name = "roam-test";
          net = 9;
          authorizedKeys = [ ];
          shares = _: [ ];
        })
      ];
      options.version = lib.mkOption { default = "one"; };
      options.microvm = {
        stateDir = lib.mkOption { default = "/var/lib/microvms"; };
        vms = lib.mkOption {
          type = lib.types.attrsOf (
            lib.types.submodule {
              options.autostart = lib.mkOption { };
              options.config = lib.mkOption {
                type = lib.types.raw;
                apply = _: { config.system.build.toplevel = version; };
              };
            }
          );
        };
      };
      options.nas.notify.onFailure = lib.mkOption { default = "none.service"; };
      config = {
        _module.args = {
          inputs = { };
          piRoamGithub = { };
        };
        users.groups.roam = { };
        environment.etc."vm-version".text = version;
        networking.interfaces.lo.ipv4.addresses = [
          {
            address = "10.77.9.2";
            prefixLength = 32;
          }
        ];
        # microvm.nix's templates, as far as the switch sees them. The shares' daemons serve one start of
        # the VM and end with it; only a restart of their unit brings new ones.
        systemd.services."microvm-virtiofsd@" = {
          partOf = [ "microvm@%i.service" ];
          restartIfChanged = false;
          serviceConfig = {
            ExecStartPre = "${pkgs.coreutils}/bin/touch /run/shares";
            ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
          };
        };
        systemd.services."microvm@" = {
          requires = [ "microvm-virtiofsd@%i.service" ];
          after = [ "microvm-virtiofsd@%i.service" ];
          restartIfChanged = false;
          script = ''
            rm /run/shares || { echo "no shares: a VM dies here"; exit 1; }
            v=$(cat /etc/vm-version) # as a VM boots what `current` links to
            sleep 2
            exec ${lib.getExe pkgs.socat} TCP-LISTEN:22,bind=10.77.9.2,reuseaddr,fork "SYSTEM:echo $v; sleep 30"
          '';
          serviceConfig = {
            ExecStop = "${pkgs.coreutils}/bin/sleep 2"; # a VM's shutdown
            SuccessExitStatus = 143;
            RestartSec = 5;
          };
        };
        systemd.services."microvm@roam-test" = {
          overrideStrategy = "asDropin";
          serviceConfig.X-RestartIfChanged = [
            ""
            true
          ];
          restartTriggers = [ version ];
        };
        systemd.services."microvm-virtiofsd@roam-test" = {
          overrideStrategy = "asDropin";
          serviceConfig.X-RestartIfChanged = [
            ""
            true
          ];
        };
      };
    };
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
  '';
}
