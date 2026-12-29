# The dashboard's page in WebKit (every browser on an iPhone) and Chromium, with made-up data that changes at
# every refresh: it loads without an error or a sideways scroll, and what someone reads stays where it is.
# Both engines, because Chromium hides jumps that a phone shows.
#
# checks.x86_64-linux.dashboard-page (tests/default.nix):  nix build path:.#checks.x86_64-linux.dashboard-page -L
{ pkgs }:
let
  dashboard = import ./dashboard/package.nix { inherit pkgs; };
  service = group: name: {
    inherit name group;
    id = pkgs.lib.toLower (builtins.replaceStrings [ " " ] [ "-" ] name);
    core = "";
    url = "";
    note = "";
    version = "";
    containers = [ ];
    asleep = false;
  };
  settings = pkgs.writeText "demo.json" (
    builtins.toJSON {
      services =
        map (service "Media") (map (n: "Service ${toString n}") (pkgs.lib.range 1 12))
        ++ map (service "Photos and documents") [
          "Immich"
          "Paperless"
          "Archive"
        ]
        ++ map (service "Foundation") (map (n: "Base ${toString n}") (pkgs.lib.range 1 9));
      disks = [
        { name = "Hard disks"; }
        { name = "NVMe"; }
      ];
      ups = "ups0";
      home = {
        lat = 52;
        lon = 8;
      };
      static = "${dashboard.code}/static";
    }
  );
in
pkgs.runCommand "nas-dashboard-page-test"
  { FONTCONFIG_FILE = pkgs.makeFontsConf { fontDirectories = [ pkgs.dejavu_fonts ]; }; }
  ''
    export HOME=$TMPDIR XDG_RUNTIME_DIR=$TMPDIR
    ${dashboard.demo settings} check
    touch $out
  ''
