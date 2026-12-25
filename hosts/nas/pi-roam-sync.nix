# Pi Roam (household agents, native service, pi-roam.nix) <-> the atlas vault, every 15 min, as root
# (roam's home is roam's alone; jonaa's vault is jonaa's):
#  - vault -> Roam: a filtered copy of the house notes (hosts/homeassistant, projects/house-plan) into
#    /var/lib/pi-roam/house-notes, owned by root, so agents only read it (~/house-notes). Only these two
#    folders, minus notes about the people (presence, phones) and about Jona's own agents.
#  - Roam -> vault: the agents' journal (/var/lib/pi-roam/house-journal, *.md only) one-way into
#    hosts/homeassistant/roam-journal/ as jonaa's files, never deleting there. The vault side is
#    Roam's: don't edit it.
# Until 2026-12-26 this ran as jonaa's user timer against the container's /volume2/docker/pi-roam.
{ lib, pkgs, ... }:
let
  vault = "/home/jonaa/atlas";
  roam = "/var/lib/pi-roam";

  excludes = pkgs.writeText "pi-roam-notes-excludes" ''
    # hosts/homeassistant
    /homeassistant/Household.md
    /homeassistant/issues/Ingo iPhone neu angemeldet.md
    /homeassistant/AGENTS/
    /homeassistant/AUDITS/
    /homeassistant/Claude Code Environment.md
    /homeassistant/Claude Bridge.md
    /homeassistant/roam-journal/
    # projects/house-plan
    /house-plan/AGENTS/
    /house-plan/Toy game Knopf im Haus.md
    # everywhere
    .obsidian/
    *.bak*
  '';

  sync = pkgs.writeShellApplication {
    name = "pi-roam-sync";
    runtimeInputs = [
      pkgs.rsync
      pkgs.coreutils
    ];
    text = ''
      journal=${vault}/hosts/homeassistant/roam-journal
      [ -d "$journal" ] || install -d -o jonaa -g admin -m 0755 "$journal"
      # Root's files, readable by roam: the agents can't change the notes.
      rsync -rt --delete --delete-excluded --chmod=D755,F644 --exclude-from=${excludes} \
        ${vault}/hosts/homeassistant ${vault}/projects/house-plan ${roam}/house-notes/
      rsync -rt -og --chown=jonaa:admin --chmod=D755,F644 \
        --include='*/' --include='*.md' --exclude='*' --max-size=1m \
        ${roam}/house-journal/ "$journal/"
    '';
  };
in
{
  systemd.services.pi-roam-sync = {
    description = "Sync house notes into Pi Roam and Roam's journal back into the vault";
    unitConfig = {
      # /home/jonaa: the vault lives in jonaa's home, the NVMe mount inside pool1's /home.
      RequiresMountsFor = [ "/home/jonaa" ];
      AssertPathIsMountPoint = [ "/home/jonaa" ];
      ConditionPathIsDirectory = [
        "${roam}/house-notes"
        "${roam}/house-journal"
      ];
    };
    serviceConfig = {
      Type = "oneshot";
      ExecStart = lib.getExe sync;
      ProtectSystem = "strict";
      ReadWritePaths = [
        "${roam}/house-notes"
        "${vault}/hosts/homeassistant/roam-journal"
      ];
      PrivateTmp = true;
      PrivateNetwork = true;
      NoNewPrivileges = true;
    };
  };

  systemd.timers.pi-roam-sync = {
    description = "Run pi-roam-sync every 15 min";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "5min";
      OnUnitActiveSec = "15min";
      AccuracySec = "1min";
    };
  };
}
