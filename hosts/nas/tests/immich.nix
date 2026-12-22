# ../immich.nix (STAGE-B row 10) without the private database: the mount namespace (/data = the
# Photos tree, with the owner/mode that tree has today; thumbs and encoded-video bound from the
# NVMe cache dir), the hold-back stamp, native postgres +
# VectorChord, and the file ownership the cutover promises. The real-dump rehearsal is in
# ../IMMICH-CUTOVER.md. The test script is ./immich.py.
{ pkgs, inputs }:
pkgs.testers.runNixOSTest {
  name = "nas-immich";
  # ../immich.nix imports the Immich module from inputs.nixpkgs-immich, and an `imports` can only
  # use special args (a _module.args.inputs, as the paperless test has, recurses).
  node.specialArgs = { inherit inputs; };

  nodes.machine =
    { lib, pkgs, ... }:
    {
      imports = [
        ../immich.nix
        (import ./fake-ha.nix { inherit inputs; }) # nas.notify, for the onFailure= of immich-server
      ];
      system.stateVersion = lib.mkForce "26.11"; # selects the postgres major the NAS gets
      time.timeZone = "Europe/Berlin";

      users.groups.admin.gid = 10;
      users.users.jonaa = {
        isNormalUser = true;
        uid = 1000;
        group = "admin";
      };
      users.groups.render = { };

      systemd.services.immich-server = {
        # No pools in a VM; docker.nix's real guards are covered elsewhere.
        requisite = lib.mkForce [ ];
        unitConfig.AssertPathIsMountPoint = lib.mkForce [ ];
      };

      virtualisation = {
        memorySize = 4096;
        cores = 2;
        diskSize = 8192;
      };
      environment.systemPackages = [ pkgs.curl ];
    };

  testScript = builtins.readFile ./immich.py;
}
