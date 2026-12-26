# The "Arr Stack" folder's VM: works through the Sonarr and Radarr queues. It reaches both only through
# ./arr-stack-api.nix, which adds their API keys and passes on a list of requests; no other LAN host.
# Shares: the folder ~/arr-stack (writable, no repository); the library, read-only, to check what is
# really in a file (audio, subtitles, the episode), without the download folders; the project's notes
# (rw, their AGENTS ro). Two notes of others it reads as copies, taken at each start of the VM.
import ./vm.nix {
  name = "roam-arr";
  net = 4;
  lan = [
    {
      host = "10.77.4.1"; # the NAS's end of this VM's network
      ports = [
        8237 # Sonarr (./arr-stack-api.nix)
        8238 # Radarr
      ];
    }
  ];

  # Its private half is roam's ~/.ssh/roam-arr on the NAS (as in archive-browser.nix).
  authorizedKeys = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIH9HbbxwTHvoUW9FsFpKtUkdkbSHiB6Wn7NzQkCFEF45 pi-roam to roam-arr"
  ];

  # A share is always a whole directory, and these are single files of folders with much more in them.
  prepareDescription = "Host key and notes for VM roam-arr";
  prepareExtra = ''
    for note in services/arr-stack.md hosts/nas/MEDIA.md; do
      if [ -f "/var/lib/pi-roam/atlas/$note" ]; then
        install -m 0640 -o root -g roam "/var/lib/pi-roam/atlas/$note" "/run/roam-arr/$(basename "$note")"
      fi
    done
  '';
  guestTmpfiles = [
    # Made by root for the mounts below it; tmpfiles refuses to follow pi's ~ into a directory of root's.
    "d /home/pi/atlas 0755 pi pi -"
    "d /home/pi/atlas/services 0755 pi pi -"
    "L+ /home/pi/atlas/services/arr-stack.md - - - - /run/roam/arr-stack.md"
    "d /home/pi/atlas/hosts 0755 pi pi -"
    "d /home/pi/atlas/hosts/nas 0755 pi pi -"
    "L+ /home/pi/atlas/hosts/nas/MEDIA.md - - - - /run/roam/MEDIA.md"
  ];

  guest =
    { pkgs, ... }:
    {
      environment.systemPackages = [ pkgs.ffmpeg-headless ]; # ffprobe
      # The library is 0770 jonaa:admin on the NAS; the VM's kernel checks the same numbers.
      users.groups.nas-media.gid = 10; # admin (../users.nix)
      users.users.pi.extraGroups = [ "nas-media" ];
    };

  shares =
    { roamHome, vault }:
    [
      {
        tag = "arr-stack";
        source = "${roamHome}/arr-stack"; # made by pi-roam.nix
        mountPoint = "/home/pi/arr-stack";
        proto = "virtiofs";
      }
      {
        tag = "atlas-arr";
        source = "${vault}/projects/arr-stack";
        mountPoint = "/home/pi/atlas/projects/arr-stack";
        proto = "virtiofs";
      }
      {
        tag = "atlas-arr-agents";
        source = "${vault}/projects/arr-stack/AGENTS";
        mountPoint = "/home/pi/atlas/projects/arr-stack/AGENTS";
        proto = "virtiofs";
        readOnly = true;
      }
    ]
    # At /data, where Sonarr and Radarr have the library: paths in their answers work as they are.
    ++
      map
        (dir: {
          tag = "media-${builtins.replaceStrings [ " " ] [ "-" ] dir}";
          source = "/volume1/Media/${dir}";
          mountPoint = "/data/${dir}";
          proto = "virtiofs";
          readOnly = true;
        })
        [
          "Shows"
          "Movies"
          "Anime"
          "Anime Movies"
          "Sendungen"
          "Filme"
        ];
}
