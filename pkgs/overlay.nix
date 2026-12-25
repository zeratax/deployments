# Local packages, shared by the NAS config, its dry-run image and its VM tests.
final: prev: {
  ugreen-btrfs-progs = final.callPackage ./ugreen-btrfs-progs.nix { };
  pi-roam = final.callPackage ./pi-roam { };
}
