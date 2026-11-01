# NixOS VM test for the ported restic backup. Runs the real units and scripts of ./default.nix
# against a tiny fake NAS (the production absolute paths, on tmpfs "pools"), a local repo on a
# labelled disk standing in for the USB drive, a fake `docker`, and a local sshd standing in for the
# Hetzner Storage Box (the offsite script's host name and port 23, resolved to localhost).
#
# Build alone:  nix build --impure --expr '
#   let flake = builtins.getFlake "path:${toString ./.}";   # from the repo root
#       pkgs = import flake.inputs.nixpkgs-unstable { system = "x86_64-linux"; config.allowUnfree = true; };
#   in import ./hosts/nas/backup/test.nix { inherit pkgs; inputs = flake.inputs; }'
# Wire into checks: `backup = import ../backup/test.nix { inherit pkgs inputs; };` in tests/default.nix.
{
  pkgs,
  # Uniform with the other tests (hosts/nas/tests); nothing here needs the flake inputs.
  inputs ? null,
}:
let
  # backup.sh only runs `docker exec <container> pg_dumpall -U <user>`. jellystat-db is "missing" on
  # purpose: a failed dump has to stay a warning.
  fakeDocker = pkgs.writeShellScriptBin "docker" ''
    [ "$1" = exec ] || { echo "fake docker: unsupported: $*" >&2; exit 2; }
    case "$2" in
      immich_postgres | paperless-db) echo "-- fake pg_dumpall of $2 (user $5)" ;;
      *) echo "Error: No such container: $2" >&2; exit 1 ;;
    esac
  '';
in
pkgs.testers.runNixOSTest {
  name = "nas-restic-backup";

  nodes.machine =
    { pkgs, ... }:
    {
      imports = [ ./default.nix ];

      virtualisation.docker.package = fakeDocker; # not enabled: only the CLI the script picks up
      virtualisation.emptyDiskImages = [ 512 ]; # /dev/vdb = the "USB disk"

      # The pools are fstab mounts like on the NAS (volume1.mount, volume2.mount: what the units
      # name in Requisite=), but noauto: the test mounts them itself, and a start of a restic unit
      # must never do that for it. (virtualisation.fileSystems: the VM module overrides fileSystems.)
      virtualisation.fileSystems = {
        "/volume1" = {
          device = "tmpfs";
          fsType = "tmpfs";
          options = [ "noauto" ];
        };
        "/volume2" = {
          device = "tmpfs";
          fsType = "tmpfs";
          options = [ "noauto" ];
        };
      };

      # The Hetzner Storage Box: offsite-copy.sh talks sftp to u628131-sub2@u628131.your-storagebox.de
      # on port 23 with /volume2/docker/restic/hetzner_ed25519 (the test generates and authorizes it).
      services.openssh = {
        enable = true;
        ports = [ 23 ];
        settings.PasswordAuthentication = false;
      };
      users.users.u628131-sub2 = {
        isNormalUser = true;
        password = "unused"; # not a locked account, so sshd lets the key in; passwords are off
      };
      networking.hosts."127.0.0.1" = [ "u628131.your-storagebox.de" ];

      environment.systemPackages = [
        pkgs.e2fsprogs
        pkgs.python3
      ];
    };

  testScript = builtins.readFile ./test-script.py;
}
