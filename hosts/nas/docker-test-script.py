# Test script for ./docker-test.nix (NixOS VM test driver; `machine`, `start_all`, `subtest` are globals).
import json
import time

PORTS_TCP = (8080, 8085, 9696, 8989, 7878, 5055, 8096, 2283, 3000, 3333, 8088, 8089, 10200, 10301, 10303)

start_all()
machine.wait_for_unit("multi-user.target")

with subtest("boot: docker does not start while pool2 is not mounted"):
    machine.succeed("mountpoint -q /volume1 && mountpoint -q /home && mountpoint -q /home/jonaa")
    machine.fail("mountpoint -q /volume2")
    machine.fail("systemctl is-active docker.service")
    machine.succeed("journalctl -b -u docker.service --no-pager | grep -qi dependency")
    # OnFailure= also fires for a start refused by Requisite=, and Jona is told
    machine.wait_until_succeeds(
        "grep -q 'NAS: docker.service did not run (a unit it needs is down)' /var/lib/fake-ha/requests.jsonl"
    )

with subtest("a socket-activated client does not mount pool2 for it (Requisite, not RequiresMountsFor)"):
    machine.succeed("mkfs.btrfs -q -L pool2 /dev/vdb")  # formatted: a mount WOULD work
    # a client on docker.socket: this is what starts docker.service for a `docker exec` from a timer
    machine.fail("curl -sf --max-time 10 --unix-socket /run/docker.sock http://localhost/_ping")
    machine.fail("mountpoint -q /volume2")
    out = machine.fail("systemctl start docker.service 2>&1")
    assert "dependency" in out.lower(), out
    machine.fail("mountpoint -q /volume2")

with subtest("pool2 mounted but no data-root: still refuses, and does not create one"):
    machine.succeed("systemctl start volume2.mount")
    machine.succeed("mountpoint -q /volume2")
    out = machine.fail("systemctl start docker.service 2>&1")
    assert "assertion failed" in out.lower(), out
    machine.fail("test -e /volume2/@docker")

with subtest("a data-root written by the previous docker major (25) as the starting point"):
    machine.succeed("mkdir /volume2/@docker")
    machine.succeed(
        "systemd-run --unit=dockerd-old -p Delegate=yes -p KillMode=process -p TasksMax=infinity dockerd-old"
    )
    machine.wait_until_succeeds("docker-old info")
    assert machine.succeed("docker-old info --format '{{.ServerVersion}} {{.Driver}}'").strip() == "25.0.16 overlay2"
    machine.succeed("docker-old load -i /etc/test/bb.tar.gz")
    machine.succeed("docker-old volume create keepvol")
    machine.succeed(
        "docker-old run --rm --network none -v keepvol:/data bb:latest /bin/sh -c 'echo precious > /data/f'"
    )
    machine.succeed("docker-old create --name keepcreated --network none bb:latest /bin/sh -c 'echo created-ok'")
    machine.succeed(
        "docker-old run -d --name keeprun --network none --restart unless-stopped bb:latest"
        " /bin/sh -c 'while true; do sleep 1; done'"
    )
    machine.succeed("systemctl stop dockerd-old.service")  # a clean stop, like a reboot
    machine.wait_until_fails("docker-old info")

with subtest("docker 29 starts on it within seconds and finds everything"):
    machine.succeed("systemctl reset-failed docker.service docker.socket")
    t0 = time.monotonic()
    machine.succeed("systemctl start docker.service")
    took = time.monotonic() - t0
    assert took < 30, f"docker.service took {took:.0f}s to start"
    info = json.loads(machine.succeed("docker info --format '{{json .}}'"))
    assert info["ServerVersion"].startswith("29."), info["ServerVersion"]
    assert info["Driver"] == "overlay2", info["Driver"]  # not the containerd image store
    assert info["DockerRootDir"] == "/volume2/@docker", info["DockerRootDir"]
    assert info["LoggingDriver"] == "json-file", info["LoggingDriver"]
    assert dict(info["DriverStatus"]).get("Backing Filesystem") == "btrfs", info["DriverStatus"]
    assert "bb:latest" in machine.succeed("docker images --format '{{.Repository}}:{{.Tag}}'")
    machine.succeed("docker volume ls -q | grep -x keepvol")
    out = machine.succeed("docker run --rm --network none -v keepvol:/data bb:latest cat /data/f")
    assert out.strip() == "precious", out
    # a container the old daemon created runs under the new runtime
    assert machine.succeed("docker start -a keepcreated").strip() == "created-ok"
    # and the one with a restart policy that was running when the old daemon stopped is back
    machine.wait_until_succeeds("docker ps --format '{{.Names}}' | grep -x keeprun")
    policy = machine.succeed("docker inspect keeprun --format '{{.HostConfig.RestartPolicy.Name}}'")
    assert policy.strip() == "unless-stopped", policy

with subtest("daemon.json and unit settings are in effect for new containers"):
    machine.succeed("docker run -d --name probe --network none bb:latest /bin/sh -c 'sleep 600'")
    cfg = json.loads(machine.succeed("docker inspect probe --format '{{json .HostConfig.LogConfig}}'"))
    assert cfg == {"Type": "json-file", "Config": {"max-file": "3", "max-size": "10m"}}, cfg
    # on UGOS containers inherit containerd's infinity; dockerd's default soft limit is 1024
    assert machine.succeed("docker exec probe /bin/sh -c 'ulimit -n'").strip() == "1048576"
    machine.succeed("docker rm -f probe")
    assert machine.succeed("systemctl show -p LimitNOFILE --value docker.service").strip() == "1048576"
    machine.succeed("docker compose version")  # the v2 plugin that jonaa uses

with subtest("the unit: Requisite+After on the pools and the share-root fixes, no stale device wait"):
    unit = machine.succeed("systemctl cat docker.service")
    assert "Requisite=volume1.mount volume2.mount home.mount home-jonaa.mount" in unit, unit
    assert "volume1.mount volume2.mount home.mount home-jonaa.mount nas-roots-volume1.service" in unit, unit
    assert "nas-roots-volume2.service nas-roots-home.service nas-roots-home-jonaa.service" in unit, unit
    assert "AssertPathIsMountPoint=/home/jonaa" in unit, unit
    assert "RequiresMountsFor" not in unit and "dev-dri" not in unit, unit
    assert "OnFailure=nas-notify@%n.service" in unit, unit

with subtest("the published ports are open in the firewall, v4 and v6 (docker-proxy listens in INPUT)"):
    for tool in ("iptables", "ip6tables"):
        rules = machine.succeed(f"{tool} -S nixos-fw")
        for port in PORTS_TCP:
            assert f"-p tcp -m tcp --dport {port} " in rules, (tool, port, rules)
        assert "-p udp -m udp --dport 7359 " in rules, (tool, rules)
