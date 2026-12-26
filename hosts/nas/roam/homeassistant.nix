# The "Home Assistant" folder's VM. Shares: the folder ~/homeassistant, its working copy read-only
# (what runs on the HA box), its repository and changes/ (jj workspaces) writable; from the vault
# hosts/homeassistant (rw, its AGENTS ro) and projects/house-plan (ro). It reaches InfluxDB and HA-MCP on
# the HA box: MCP requests leave from the machine a session works on.
import ./vm.nix {
  name = "roam-ha";
  net = 1;
  # "Pi's key" of the folder's SSH host: the private half is in Roam's vault.
  authorizedKeys = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFcmo9aJ+wf3e8GhxHrXbdbgeDalAg2mPbKjYZGOJ7f4 pi-roam-ssh"
  ];
  githubRepos = [ "home-assistant-config" ];
  lan = [
    {
      host = "192.168.178.181"; # the HA box
      ports = [
        8086 # InfluxDB (the folder's history queries)
        9584 # HA-MCP (its MCP server)
      ];
    }
  ];

  # The folder's InfluxDB connection (read-only token) from roam's home.
  prepareDescription = "Host key and influx.env for VM roam-ha";
  prepareExtra = ''
    if [ -f /var/lib/pi-roam/.config/house/influx.env ]; then
      install -m 0640 -o root -g roam /var/lib/pi-roam/.config/house/influx.env /run/roam-ha/influx.env
    fi
  '';
  guestTmpfiles = [
    "d /home/pi/.config/house 0755 pi pi -"
    "L+ /home/pi/.config/house/influx.env - - - - /run/roam/influx.env"
  ];

  shares =
    { roamHome, vault }:
    let
      folder = "${roamHome}/homeassistant"; # the project's folder (pi-roam.nix)
      dirs = [
        ".jj"
        ".git"
        "changes"
      ];
    in
    [
      # The folder: its working copy is what runs on the HA box, kept at the newest main by
      # pi-roam-ha-live on the NAS, so read-only here; edits only in jj workspaces under
      # changes/. jj needs the repository itself (.jj, and .git: it is colocated) writable.
      {
        tag = "homeassistant";
        source = folder;
        mountPoint = "/home/pi/homeassistant";
        proto = "virtiofs";
        readOnly = true;
      }
    ]
    ++ map (dir: {
      tag = "homeassistant-${builtins.replaceStrings [ "." ] [ "" ] dir}";
      source = "${folder}/${dir}";
      mountPoint = "/home/pi/homeassistant/${dir}";
      proto = "virtiofs";
    }) dirs
    ++ [
      # The vault (pi-roam-vault.nix: roam's view, so pi writes as jonaa), at the paths main
      # sessions see under ~/atlas. The folder's own notes read-write, all of them (it needs to
      # know about the people too); its AGENTS read-only, mounted over them, because agents follow
      # those instead of checking them; the house plan read-only.
      {
        tag = "atlas-ha";
        source = "${vault}/hosts/homeassistant";
        mountPoint = "/home/pi/atlas/hosts/homeassistant";
        proto = "virtiofs";
      }
      {
        tag = "atlas-ha-agents";
        source = "${vault}/hosts/homeassistant/AGENTS";
        mountPoint = "/home/pi/atlas/hosts/homeassistant/AGENTS";
        proto = "virtiofs";
        readOnly = true;
      }
      {
        tag = "atlas-house-plan";
        source = "${vault}/projects/house-plan";
        mountPoint = "/home/pi/atlas/projects/house-plan";
        proto = "virtiofs";
        readOnly = true;
      }
    ];
}
