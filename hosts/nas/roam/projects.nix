# The "Projects" folder's VM: one for all ordinary projects, so that a new one needs no pull request and no
# deploy. Folders with special access, or whose agents read text by strangers, keep a VM of their own.
# Shares: ~/projects, one folder per project (they see each other); the notes ~/atlas/projects/<name> of the
# projects on the list; ~/a2f-data, read-only, without review/ (the review player's token).
# No LAN host; the internet is open.
#
# The list, ~/.config/house/projects-vm.list on the NAS, is written by main sessions and not visible in the
# VM. A change applies at once, without a restart. One entry per line, anything else is ignored:
#   repo <name>    zeratax/<name>: the VM's GitHub token covers it
#   notes <name>   the vault's projects/<name>, writable, its AGENTS read-only
#
# A dev server on 0.0.0.0:<port>, 3000-9999, is https://p<port>.dev.internal.abdinghoff.org: LAN and
# tailnet, behind the login, group admin (../caddy.nix, ../sso.nix).
# Test: ../tests/roam-projects.nix.
{
  config,
  pkgs,
  utils,
  ...
}:
let
  name = "roam-proj";
  list = "/var/lib/pi-roam/.config/house/projects-vm.list";
  notes = "/run/${name}-notes";
  a2f = "/run/${name}-a2f";
  id = toString;
  inherit (config.users) users groups;
in
{
  imports = [
    (import ./vm.nix {
      inherit name;
      net = 5; # ../caddy.nix has the address
      vcpu = 4;
      mem = 6144;
      storeOverlaySize = 32768; # several projects' dev shells
      cacheSize = 8192;
      githubList = list;

      # Its private half is roam's ~/.ssh/roam-proj on the NAS (as in archive-browser.nix).
      authorizedKeys = [
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJOjoT8e0dC/hhTmfd6GYVRkyADCm6STZgbnzXvB583v pi-roam to roam-proj"
      ];

      guest = {
        networking.firewall.allowedTCPPortRanges = [
          {
            from = 3000;
            to = 9999;
          }
        ];
        # Vite refuses names it doesn't know.
        environment.sessionVariables.__VITE_ADDITIONAL_SERVER_ALLOWED_HOSTS = ".dev.internal.abdinghoff.org";
        # uv's own Python, for wheels with native code (see archive-browser.nix).
        programs.nix-ld.enable = true;
        environment.etc."uv/uv.toml".text = "python-preference = \"only-managed\"\n";
      };
      guestTmpfiles = [
        "d /home/pi/atlas 0755 pi pi -" # made by root for the mounts below it
        "d /home/pi/.cache/uv-data 0755 pi pi -"
        "d /home/pi/.local 0755 pi pi -"
        "d /home/pi/.local/share 0755 pi pi -"
        "L+ /home/pi/.local/share/uv - - - - /home/pi/.cache/uv-data"
      ];

      shares =
        { roamHome, ... }:
        [
          {
            tag = "projects";
            source = "${roamHome}/projects"; # made by pi-roam.nix
            mountPoint = "/home/pi/projects";
            proto = "virtiofs";
          }
          {
            tag = "atlas-projects";
            source = notes;
            mountPoint = "/home/pi/atlas/projects";
            proto = "virtiofs";
          }
          {
            tag = "a2f-data";
            source = a2f;
            mountPoint = "/home/pi/a2f-data";
            proto = "virtiofs";
            readOnly = true;
          }
        ];
    })
  ];

  # Both must exist, or virtiofsd and with it the VM doesn't start. ":": a mounted one is left alone.
  systemd.tmpfiles.rules = [
    "d ${notes} 0755 root root -"
    "d ${a2f} :0755 :root :root -"
  ];

  # audio2funscript's audio and features, jonaa's files seen as roam's (as in ../pi-roam-vault.nix).
  systemd.mounts = [
    {
      description = "audio2funscript's data for VM ${name}";
      what = "/home/jonaa/a2f-data";
      where = a2f;
      type = "none";
      options = "bind,ro,X-mount.idmap=u:${id users.jonaa.uid}:${id users.roam.uid}:1 g:${id groups.admin.gid}:${id groups.roam.gid}:1";
      wantedBy = [ "microvm-virtiofsd@${name}.service" ];
      before = [ "microvm-virtiofsd@${name}.service" ];
      unitConfig.ConditionPathIsDirectory = "/home/jonaa/a2f-data";
    }
  ];
  systemd.services."microvm-virtiofsd@${name}" = {
    after = [ "${utils.escapeSystemdPath a2f}.mount" ];
    serviceConfig.InaccessiblePaths = [ "-${a2f}/review" ];
  };

  # The listed notes, bind-mounted into the one directory the VM shares. They reach a running virtiofsd
  # through mount propagation, so this unit must stay in the NAS's own mount namespace (no PrivateTmp,
  # no ProtectSystem).
  systemd.services."${name}-notes" = {
    description = "Vault notes of the listed projects for VM ${name}";
    wantedBy = [ "microvm@${name}.service" ];
    before = [ "microvm-virtiofsd@${name}.service" ];
    unitConfig = {
      ConditionPathExists = list;
      RequiresMountsFor = [ "/var/lib/pi-roam/atlas" ];
    };
    path = [ pkgs.util-linux ];
    serviceConfig.Type = "oneshot";
    script = ''
      vault=/var/lib/pi-roam/atlas/projects
      declare -A wanted
      while read -r kind name rest; do
        [ "$kind" = notes ] && [ -z "$rest" ] && [[ $name =~ ^[A-Za-z0-9_-][A-Za-z0-9._-]*$ ]] || continue
        # A link could lead anywhere on the NAS.
        if [ -d "$vault/$name" ] && [ ! -L "$vault/$name" ]; then
          wanted[$name]=1
        else
          echo "no folder projects/$name in the vault" >&2
        fi
      done <${list}
      for at in ${notes}/*/; do
        [ -d "$at" ] || continue
        name=$(basename "$at")
        [ -z "''${wanted[$name]-}" ] || continue
        ! mountpoint -q "$at" || umount -R -l "$at"
        rmdir "$at"
        echo "no longer shared: $name"
      done
      for name in "''${!wanted[@]}"; do
        at=${notes}/$name
        mkdir -p "$at"
        ! mountpoint -q "$at" || continue
        mount --bind "$vault/$name" "$at"
        if [ -d "$at/AGENTS" ] && [ ! -L "$at/AGENTS" ]; then
          mount -o bind,ro "$vault/$name/AGENTS" "$at/AGENTS"
        fi
        echo "shared: $name"
      done
    '';
  };
  systemd.paths."${name}-notes" = {
    wantedBy = [ "paths.target" ];
    pathConfig.PathChanged = list;
  };
}
