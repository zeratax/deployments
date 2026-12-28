# ../jellystat.nix (STAGE-B row 12) without the private database, next to nixpkgs' stock
# services.jellystat. A task (the backup, which needs no Jellyfin server) runs through the same
# worker threads as the hourly and full syncs, so it shows whether jellystat starts in the right
# directory. The test script is ./jellystat.py.
#
#   machine: our module. Held back by the restore stamp; then a backup succeeds (200, a file in
#            /var/lib/jellystat/backups), the process runs in backend/, and :3000 answers on IPv4
#            and IPv6.
#   stock:   plain services.jellystat with pkgs.jellystat. Its wrapper starts in share/jellystat,
#            so the same backup fails with "Cannot find module …/share/jellystat/tasks/…". This
#            subtest failing means nixpkgs fixed the wrapper: drop the workaround in ../jellystat.nix
#            (TODO "Back to official versions").
{ pkgs, inputs }:
pkgs.testers.runNixOSTest {
  name = "nas-jellystat";

  nodes = {
    machine =
      { lib, pkgs, ... }:
      {
        imports = [
          ../jellystat.nix
          (import ./fake-ha.nix { inherit inputs; }) # nas.notify, for the onFailure= of jellystat
        ];
        system.stateVersion = lib.mkForce "26.11"; # selects the postgres major the NAS gets
        time.timeZone = "Europe/Berlin";
        # fake-ha.nix skips sops activation, so the sops path would not exist.
        services.jellystat.secretFiles.JWT_SECRET = lib.mkForce (pkgs.writeText "jwt" "test-jwt-secret");
        virtualisation.memorySize = 2048;
        environment.systemPackages = [ pkgs.curl pkgs.jq ];
        # The dashboard reads who is watching from this database (../dashboard/watching.sql).
        users.users.nas-dashboard.isNormalUser = true;
        environment.etc."watching.sql".source = ../dashboard/watching.sql;
        environment.etc."watching-grant.sql".source = ../dashboard/watching-grant.sql;
      };

    stock =
      { lib, pkgs, ... }:
      {
        services.jellystat = {
          enable = true;
          secretFiles.JWT_SECRET = pkgs.writeText "jwt" "test-jwt-secret";
        };
        system.stateVersion = lib.mkForce "26.11";
        virtualisation.memorySize = 2048;
        environment.systemPackages = [ pkgs.curl pkgs.jq ];
      };
  };

  testScript = builtins.readFile ./jellystat.py;
}
