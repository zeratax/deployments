# NixOS VM test for the ported restic backup. Runs the real units and scripts of ./default.nix
# against a tiny fake NAS (the production absolute paths, on tmpfs "pools"), a local repo on a
# labelled disk standing in for the USB drive, a fake `docker`, and a local sshd standing in for the
# Hetzner Storage Box (the offsite scripts' host name and port 23, resolved to localhost): the weekly
# copy of the main set, the nightly direct upload of the irreplaceable set, and the prunes that wait
# for it. Failed and refused runs are pushed to (a fake) Home Assistant through notify.nix.
#
# checks.x86_64-linux.restic-backup (tests/default.nix):
#   nix build path:.#checks.x86_64-linux.restic-backup -L
{
  pkgs,
  inputs, # sops-nix, for notify.nix (tests/fake-ha.nix)
}:
let
  # backup.sh runs `docker exec <container> pg_dumpall -U <user>` and asks `docker inspect` whether
  # immich_postgres runs. jellystat-db is "missing" on purpose: a failed dump has to stay a warning.
  # The flag files switch the Immich container: running (inspect says true), broken (exec fails
  # after printing a partial dump, as a crashed pg_dumpall would).
  fakeDocker = pkgs.writeShellScriptBin "docker" ''
    case "$1" in
      inspect)
        if [ -e /run/fake-immich-running ]; then echo true; else echo false; fi ;;
      exec)
        case "$2" in
          immich_postgres)
            if [ -e /run/fake-immich-broken ]; then
              echo "-- partial dump"; echo "pg_dumpall: error: connection lost" >&2; exit 1
            fi
            echo "-- fake pg_dumpall of $2 (user $5)" ;;
          paperless-db) echo "-- fake pg_dumpall of $2 (user $5)" ;;
          *) echo "Error: No such container: $2" >&2; exit 1 ;;
        esac ;;
      *) echo "fake docker: unsupported: $*" >&2; exit 2 ;;
    esac
  '';
in
pkgs.testers.runNixOSTest {
  name = "nas-restic-backup";

  nodes.machine =
    { pkgs, ... }:
    {
      imports = [
        ./default.nix
        (import ../tests/fake-ha.nix { inherit inputs; })
      ];

      virtualisation.docker.package = fakeDocker; # not enabled: only the CLI the script picks up

      # The native Immich postgres of the cutover: an empty "immich" database, the restored one
      # (a table named asset) is created by the test.
      services.postgresql = {
        enable = true;
        ensureDatabases = [ "immich" ];
      };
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
