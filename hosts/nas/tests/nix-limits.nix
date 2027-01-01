# ../nix-limits.nix: a build that starts itself again without end fails, and the machine stays usable. Run it
# in CI or another throwaway machine, not on the NAS: if the limit is broken, the VM's host feels it.
{ pkgs }:
pkgs.testers.runNixOSTest {
  name = "nix-limits";
  nodes.nas =
    { lib, ... }:
    {
      imports = [ ../nix-limits.nix ];
      virtualisation.memorySize = 2048;
      virtualisation.writableStore = true;
      nix.settings.substituters = lib.mkForce [ ];
      # A VM this small can't carry the real number; that one is checked by its value below.
      specialisation.small.configuration.systemd.services.nix-daemon.serviceConfig = {
        TasksMax = lib.mkOverride 10 1000;
        MemoryMax = lib.mkForce "1G";
      };
      environment.etc."chain.nix".text = ''
        derivation {
          name = "chain";
          system = "${pkgs.stdenv.hostPlatform.system}";
          builder = "/bin/sh";
          # Each one starts the next and waits for it.
          args = [ (builtins.toFile "chain.sh" "/bin/sh $0; exit 1") ];
        }
      '';
      environment.etc."fine.nix".text = ''
        derivation {
          name = "fine";
          system = "${pkgs.stdenv.hostPlatform.system}";
          builder = "/bin/sh";
          args = [ "-c" "echo built > $out" ];
        }
      '';
    };
  testScript = ''
    nas.wait_for_unit("multi-user.target")
    limits = nas.succeed("systemctl show nix-daemon -p TasksMax -p MemoryMax -p MemorySwapMax -p CPUWeight -p IOWeight")
    print(limits)
    for line in ["TasksMax=16384", f"MemoryMax={16 * 2**30}", f"MemorySwapMax={4 * 2**30}", "CPUWeight=20", "IOWeight=20"]:
        assert line in limits.splitlines(), line

    nas.succeed("/run/current-system/specialisation/small/bin/switch-to-configuration test")
    assert "TasksMax=1000" in nas.succeed("systemctl show nix-daemon -p TasksMax")
    nas.succeed("systemctl restart nix-daemon.service")
    # As a user: root would build without the daemon, outside its limits.
    nas.succeed("useradd -m someone")
    build = "su someone -c 'NIX_REMOTE=daemon nix-build --no-out-link /etc/{}.nix' 2>&1"
    rc, out = nas.execute("timeout 120 " + build.format("chain"), timeout=150)
    print(out[-2000:])
    assert rc not in (0, 124), f"the endless build ended with {rc}"
    peak = int(nas.succeed("cat /sys/fs/cgroup/system.slice/nix-daemon.service/pids.peak"))
    assert 500 < peak <= 1000, f"{peak} tasks"

    # The box answers, and the next build works.
    nas.succeed("true", timeout=5)
    nas.succeed(build.format("fine"))
  '';
}
