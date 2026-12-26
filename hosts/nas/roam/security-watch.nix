# The "Security Watch" folder's VM: writes the weekly report from what security-watch collected. The
# collecting, the container updates and the known-exploited alert stay jonaa's user unit on the NAS
# (user-services.nix). Its agent reads advisories and web pages, i.e. text by strangers, so it gets no LAN
# host and nothing to change but its own repository. Shares: the folder ~/security-watch (the repository,
# writable); the collected data and the project's notes, which hold the report's prompt, read-only.
import ./vm.nix {
  name = "roam-watch";
  net = 3;
  githubRepos = [ "security-watch" ];

  # Its private half is roam's ~/.ssh/roam-watch on the NAS (as in archive-browser.nix).
  authorizedKeys = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICxxBGlQW58DLQJlc3Akbl+1lwlPuPz6lmyeUuRGIP5F pi-roam to roam-watch"
  ];

  # What Roam's Automation plugin can wait for (gates): here the end of the NAS's scan. From the store,
  # so the agents can't change what wakes them.
  guest =
    { pkgs, ... }:
    let
      gates = pkgs.writeTextFile {
        name = "roam-watch-gates";
        destination = "/file-has-line.sh";
        executable = true;
        text = ''
          #!/usr/bin/env bash
          # Waits for a line in a file, such as the one a job's log ends with. A missing file counts as
          # not yet.
          # Usage: file-has-line.sh <file> <extended regex>
          #   file-has-line.sh ~/security-watch-data/run-2027-01-03.log 'run complete'
          # Exit 0 = found (the last matching line is printed), 1 = not yet, 2 = usage error or unreadable.
          [ $# -eq 2 ] || { echo "usage: file-has-line.sh <file> <extended regex>" >&2; exit 2; }
          file=''${1/#\~/$HOME}
          [ -e "$file" ] || { echo "no $file yet"; exit 1; }
          lines=$(grep -E -e "$2" -- "$file")
          case $? in
            0) tail -n 1 <<<"$lines" ;;
            1) echo "no such line in $file yet"; exit 1 ;;
            *) exit 2 ;;
          esac
        '';
      };
    in
    {
      systemd.tmpfiles.rules = [
        "d /home/pi/.agents 0755 pi pi -"
        "L+ /home/pi/.agents/gates - - - - ${gates}"
      ];
    };

  shares =
    { roamHome, vault }:
    [
      {
        tag = "security-watch";
        source = "${roamHome}/security-watch"; # made by pi-roam.nix
        mountPoint = "/home/pi/security-watch";
        proto = "virtiofs";
      }
      # One JSON file and one run log per run (deploy/run.sh in the repository).
      {
        tag = "secwatch-data";
        source = "/home/jonaa/projects/security-watch/data";
        mountPoint = "/home/pi/security-watch-data";
        proto = "virtiofs";
        readOnly = true;
      }
      {
        tag = "atlas-secwatch";
        source = "${vault}/projects/security-watch";
        mountPoint = "/home/pi/atlas/projects/security-watch";
        proto = "virtiofs";
        readOnly = true;
      }
    ];
}
