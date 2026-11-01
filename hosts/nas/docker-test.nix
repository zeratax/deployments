# NixOS VM test for ./docker.nix: dockerd comes up from the daemon.json on a btrfs data-root
# written by the PREVIOUS docker major (docker_25 stands in for UGOS's 26.1, the nearest packaged),
# within seconds; it refuses to start while a pool is not mounted, never mounts one for itself, and
# never starts on a missing data-root; new containers get the log rotation and the raised open-files
# limit, and the published ports are open in the firewall. A start that stalls 90 s on a device unit
# that never appears (the dev-dri wants/after of the first version) fails the time bound.
#
# Differences from the NAS: UGOS ran dockerd on the system containerd, here the old daemon uses
# its managed one (its state lives under the data-root, so this is the stricter case); the container
# workload is a busybox image with --network none.
#
# Build alone:  nix build --impure --expr '
#   let flake = builtins.getFlake "path:${toString ./.}";   # from the repo root
#       pkgs = import flake.inputs.nixpkgs-unstable { system = "x86_64-linux"; config.allowUnfree = true; };
#   in import ./hosts/nas/docker-test.nix { inherit pkgs; inputs = flake.inputs; }'
# Wire into checks: `docker = import ../docker-test.nix { inherit pkgs inputs; };` in tests/default.nix.
{
  pkgs,
  # Uniform with the other tests (hosts/nas/tests); nothing here needs the flake inputs.
  inputs ? null,
}:
let
  # What the "old" daemon creates and the new one must find again.
  image = pkgs.dockerTools.buildImage {
    name = "bb";
    tag = "latest";
    copyToRoot = pkgs.buildEnv {
      name = "bb-root";
      paths = [ pkgs.busybox ];
      pathsToLink = [ "/bin" ];
    };
    config.Cmd = [ "/bin/sh" ];
  };

  # The previous major as a standalone daemon on the same data-root, with its own socket and
  # exec-root, started by the test before the NixOS-managed docker ever runs.
  dockerdOld = pkgs.writeShellScriptBin "dockerd-old" ''
    exec ${pkgs.docker_25}/bin/dockerd --data-root=/volume2/@docker --storage-driver=overlay2 \
      --host=unix:///run/docker-old.sock --exec-root=/run/docker-old --pidfile=/run/docker-old.pid \
      --iptables=false --ip6tables=false --bridge=none --ip-forward=false
  '';
  dockerOld = pkgs.writeShellScriptBin "docker-old" ''
    exec ${pkgs.docker_25}/bin/docker --host unix:///run/docker-old.sock "$@"
  '';
in
pkgs.testers.runNixOSTest {
  name = "nas-docker";

  nodes.machine =
    { pkgs, ... }:
    {
      imports = [ ./docker.nix ];

      virtualisation.memorySize = 2048;
      virtualisation.emptyDiskImages = [ 2048 ]; # /dev/vdb = pool2
      boot.supportedFilesystems = [ "btrfs" ];

      # volume1/home are mounted at boot, pool2 is not (noauto, and not even formatted yet): the
      # first thing to prove is that docker waits for / refuses without it. (virtualisation.
      # fileSystems: the VM module overrides fileSystems.)
      virtualisation.fileSystems = {
        "/volume1" = {
          device = "tmpfs";
          fsType = "tmpfs";
        };
        "/home" = {
          device = "/home";
          fsType = "none";
          options = [ "bind" ];
        };
        "/volume2" = {
          device = "/dev/vdb";
          fsType = "btrfs";
          options = [ "noauto" ];
        };
      };

      environment.etc."test/bb.tar.gz".source = image;
      environment.systemPackages = [
        pkgs.btrfs-progs
        pkgs.curl
        dockerdOld
        dockerOld
      ];
    };

  testScript = builtins.readFile ./docker-test-script.py;
}
