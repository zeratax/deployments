# Pi Roam (household agents, container /volume2/docker/pi-roam) <-> the atlas vault, every 15 min:
#  - vault -> Roam: a filtered copy of the house notes (hosts/homeassistant, projects/house-plan) into
#    /volume2/docker/pi-roam/house-notes, which compose mounts read-only at ~/house-notes. Only these two
#    folders, minus notes about the people (presence, phones) and about Jona's own agents.
#  - Roam -> vault: the agents' journal (/volume2/docker/pi-roam/house-journal, *.md only) one-way into
#    hosts/homeassistant/roam-journal/, never deleting there. The vault side is Roam's: don't edit it.
{ lib, pkgs, ... }:
let
  user = "jonaa";
  vault = "/home/jonaa/atlas";
  roam = "/volume2/docker/pi-roam";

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
    runtimeInputs = [ pkgs.rsync pkgs.coreutils ];
    text = ''
      notes=${roam}/house-notes
      mkdir -p "$notes" ${roam}/house-journal ${vault}/hosts/homeassistant/roam-journal
      rsync -rt --delete --delete-excluded --exclude-from=${excludes} \
        ${vault}/hosts/homeassistant ${vault}/projects/house-plan "$notes/"
      rsync -rt --include='*/' --include='*.md' --exclude='*' --max-size=1m \
        ${roam}/house-journal/ ${vault}/hosts/homeassistant/roam-journal/
    '';
  };

  base = {
    unitConfig = {
      ConditionUser = user;
      # /home/jonaa: the vault lives in jonaa's home, the NVMe mount inside pool1's /home.
      RequiresMountsFor = [ "/home/jonaa" "/volume2" ];
      AssertPathIsMountPoint = [ "/home/jonaa" "/volume2" ];
    };
  };
in
{
  systemd.user.services.pi-roam-sync = lib.recursiveUpdate base {
    description = "Sync house notes into Pi Roam and Roam's journal back into the vault";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = lib.getExe sync;
    };
  };

  systemd.user.timers.pi-roam-sync = lib.recursiveUpdate base {
    description = "Run pi-roam-sync every 15 min";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "5min";
      OnUnitActiveSec = "15min";
      AccuracySec = "1min";
    };
  };
}
