# Pi Roam as a native service, replacing the container /volume2/docker/pi-roam (design: vault
# "hosts/nas/Pi Roam on NixOS"). Package: pkgs/pi-roam (npm, unpatched).
#
# Serves roam.abdinghoff.org (Caddy -> 127.0.0.1:8801) since the cutover of 2026-12-26, which took
# over the container's Pi (store, vault key, sessions), so its people (Ingo too) and their sign-ins
# carried over; the container is stopped, its data kept.
#   owner link: `sudo -u roam -H /etc/profiles/per-user/roam/bin/pi-roam login --link` on the NAS
#
# roam's home /var/lib/pi-roam is /home/pi inside the service (BindPaths), and holds only:
#   atlas/            the Obsidian vault, read-write (pi-roam-vault.nix); folder VMs get parts of it
#   homeassistant/    the Home Assistant project's folder: what runs on the box (pi-roam-ha-live);
#                     changes in changes/<slug>, one jj workspace per pull request
#   esphome/          configurations and secrets of the ESPHome devices that folder's VM may install on
#                     (roam/homeassistant.nix)
#   archive-browser/  the Archive Browser project's folder: a clone of its repository, worked on in
#                     its VM (roam/archive-browser.nix)
#   archive-backends/ one clone per archiver Archive Browser runs (audiochan, hotaudio, …), made and
#                     worked on in the same VM
#   arr-stack/        the Arr Stack project's folder, no repository; worked on in its VM
#                     (roam/arr-stack.nix)
#   security-watch/   the Security Watch project's folder: a clone of its repository, worked on in its
#                     VM (roam/security-watch.nix)
#   projects/<name>/  the ordinary projects, one folder each; worked on in the VM they share
#                     (roam/projects.nix)
#   plugins/<name>/   our own plugins, one repository each, installed as folder sources
#   .config/pi/       the agents' AGENTS.md and mcp.json (Roam's); .config/house/influx.env (HA folder)
#                     and projects-vm.list (what the projects' VM gets, roam/projects.nix)
#   .local/share/pi/  Roam's data: store, sign-ins, and the scratch folder Roam makes per session
#   .ssh/             one key per folder VM whose profile names it (roam/*.nix, authorizedKeys)
#   caches            .cache, .npm and the like
# Sessions work in their scratch folder or a project's folder, never elsewhere in ~ (AGENTS.md says
# so). Anything else found here is a leftover: list it, don't keep it (vault AGENTS/CONTEXT.md).
#
# - User `roam` (1120), not jonaa, not root, not in `docker` (that would be root), no sudo
#   (NoNewPrivileges). Home /var/lib/pi-roam on the NVMe system disk; ProtectHome hides /home.
# - `pi-roam start` runs Roam's own supervisor, so restarts from the Plugins page and the agents'
#   restart tool work (`pi-roam server` would run without it).
# - Device policy /etc/pi/pi.json: agents may make plugins (the owner, 2026-12-25: without that Roam is
#   of little use), so the owner's plugin folder loads and `dir:` sources anywhere in roam's home
#   install. Accepted risk: an agent can run code in the server, which holds the sign-ins. Sources
#   from elsewhere only from zeratax's GitHub and the Automation plugin; no Radius relay (public
#   access goes through Caddy).
# - GitHub as the App "Pi Roam Bot" through short-lived installation tokens (see `github` below).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  port = 8801;
  home = "/var/lib/pi-roam";
  haFolder = "${home}/homeassistant"; # the Home Assistant project's folder
  roam = pkgs.pi-roam;
  # Roam's own Node for the agents: checking a plugin needs the version Roam asks for, which nixpkgs
  # can lag behind. Only these names, so nothing else of Roam's reaches PATH.
  roamNode = pkgs.runCommand "pi-roam-node" { } ''
    mkdir -p $out/bin
    ln -s ${roam}/lib/pi-roam/node/bin/{node,npm,npx} $out/bin/
  '';

  # GitHub: the App "Pi Roam Bot" (installed on all of zeratax's repos; Contents, Pull requests,
  # Artifact metadata; Checks, Commit statuses and Actions to read; no Workflows). `main` everywhere
  # needs a PR with one approval, and the App is on no bypass list (vault: hosts/nas/Pi Roam on NixOS
  # § 4). `roam` never sees the App's key: pi-roam-github-token (root, no capabilities) mints a 1 h
  # installation token every 45 min into /run/pi-roam-github/token (root:roam 0640); git and gh read
  # only that.
  github = {
    appId = 6396725;
    installationId = 197494722;
    botName = "pi-roam-bot[bot]";
    botEmail = "373665756+pi-roam-bot[bot]@users.noreply.github.com";
    tokenFile = "/run/pi-roam-github/token";
  };

  # Optional $1: the request body, to limit the token to some repositories and permissions (the
  # folder VMs, roam-vms.nix); without it the token has everything the installation has.
  mintToken = pkgs.writeShellApplication {
    name = "pi-roam-github-token";
    runtimeInputs = with pkgs; [
      openssl
      curl
      jq
      coreutils
    ];
    text = ''
      body=''${1:-}
      limit=()
      if [ -n "$body" ]; then
        limit=(-H 'Content-Type: application/json' --data-raw "$body")
      fi
      key=${config.sops.secrets."pi-roam-github-app-key".path}
      b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }
      now=$(date +%s)
      h=$(printf '{"alg":"RS256","typ":"JWT"}' | b64url)
      p=$(printf '{"iat":%d,"exp":%d,"iss":"%s"}' $((now - 60)) $((now + 540)) "${toString github.appId}" | b64url)
      s=$(printf '%s.%s' "$h" "$p" | openssl dgst -sha256 -binary -sign "$key" | b64url)
      # The JWT goes in on stdin, never into argv.
      resp=$(printf 'Authorization: Bearer %s.%s.%s\n' "$h" "$p" "$s" \
        | curl -fsS --retry 3 -X POST -H @- \
            -H 'Accept: application/vnd.github+json' -H 'X-GitHub-Api-Version: 2022-11-28' \
            "''${limit[@]}" \
            "https://api.github.com/app/installations/${toString github.installationId}/access_tokens")
      token=$(jq -r '.token // empty' <<<"$resp")
      expires=$(jq -r '.expires_at // empty' <<<"$resp")
      if [ -z "$token" ]; then
        echo "GitHub's answer has no token" >&2
        exit 1
      fi
      tmp=$(mktemp -p "$RUNTIME_DIRECTORY" .token.XXXXXX)
      printf '%s' "$token" >"$tmp"
      chmod 0640 "$tmp"
      mv -f "$tmp" "$RUNTIME_DIRECTORY/token"
      echo "installation token renewed, expires $expires"
    '';
  };

  # git: answers only for github.com, with the current installation token. The mk* take the token
  # file, so the folder VMs (roam-vms.nix) use the same with their own token.
  mkGitCredential =
    tokenFile:
    pkgs.writeShellScript "pi-roam-git-credential" ''
      [ "$1" = get ] || exit 0
      host=
      while IFS= read -r line && [ -n "$line" ]; do
        case $line in host=*) host=''${line#host=} ;; esac
      done
      [ "$host" = github.com ] || exit 0
      token=$(cat ${tokenFile} 2>/dev/null) || exit 0
      printf 'username=x-access-token\npassword=%s\n' "$token"
    '';
  jjConfig = pkgs.writeText "pi-roam-jj-config.toml" ''
    [user]
    name = "${github.botName}"
    email = "${github.botEmail}"
  '';
  mkGitConfig =
    tokenFile:
    pkgs.writeText "pi-roam-gitconfig" ''
      [user]
      	name = ${github.botName}
      	email = ${github.botEmail}
      [credential "https://github.com"]
      	helper = ${mkGitCredential tokenFile}
      # The token works over https only, so ssh remotes go there too (git, jj, Nix's git+ssh inputs).
      [url "https://github.com/"]
      	insteadOf = git@github.com:
      	insteadOf = ssh://git@github.com/
    '';

  # gh with the current installation token (the token changes every 45 min, so no gh login).
  mkGh =
    tokenFile:
    pkgs.writeShellScriptBin "gh" ''
      if ! token=$(cat ${tokenFile} 2>/dev/null); then
        echo "gh: no GitHub App token in ${tokenFile} (see pi-roam-github-token.service)" >&2
        exit 1
      fi
      GH_TOKEN=$token exec ${lib.getExe pkgs.gh} "$@"
    '';
  gitConfig = mkGitConfig github.tokenFile;
  ghWithToken = mkGh github.tokenFile;
in
{
  imports = [ ./notify.nix ];

  # For the folder VMs (roam-vms.nix): the same App and identity, with tokens of their own.
  _module.args.piRoamGithub = {
    inherit
      mintToken
      mkGitConfig
      mkGh
      jjConfig
      ;
  };

  users.groups.roam.gid = 1120;
  users.users.roam = {
    isSystemUser = true;
    uid = 1120;
    group = "roam";
    inherit home;
    createHome = true;
    homeMode = "700";
    shell = pkgs.bashInteractive; # $SHELL for the agents' terminals; no password, no ssh login
    packages = [ roam ];
  };

  # Root's and read-only, as Roam requires of device policy (a symlink into the store is fine:
  # only writability by others is refused).
  environment.etc."pi/pi.json".text = builtins.toJSON {
    plugins = {
      allowSources = [
        # Plugins agents make: repositories anywhere in roam's home (`pi-roam plugin install ~/work/x`).
        { folder = home; }
        { folder = "/home/pi"; } # the same folder, as sources installed in the container name it
        { git = "github.com/zeratax/*"; }
        # Automation (scheduled runs, HA proposals); the house copy only existed to allow Roam 1.10.
        { git = "github.com/badlogic/pi-roam-automation"; }
      ];
      deny = [ "pi.radius" ];
    };
  };

  # Home Assistant with full access (the owner, 2026-12-26: not just what Assist exposes): the HA-MCP
  # integration inside HA (ha-mcp 9.5.0, acting as an HA administrator account, local network only).
  # NOT configured here: entries of /etc/pi/mcp.json (and of the Pi's own mcp.json) are servers at
  # Global, and Global's tools reach every folder below. The server is a thing in the "Home Assistant"
  # folder's Settings, so only that folder's sessions get the HA admin tools (folders get only what
  # their project needs; Global is for administration). Its URL, the credential, is kept encrypted in
  # ./secrets/pi-roam-ha-mcp-url (sops binary) as the record, deployed nowhere.

  sops.secrets."pi-roam-github-app-key" = {
    sopsFile = ./secrets/pi-roam-github-app.pem; # the App's private key, sops binary format
    format = "binary"; # root 0400: only pi-roam-github-token reads it
  };

  systemd.services.pi-roam-github-token = {
    description = "GitHub App installation token for Pi Roam (Pi Roam Bot)";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    onFailure = [ config.nas.notify.onFailure ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = lib.getExe mintToken;
      # root only to read the 0400 key; no capabilities, so nothing beyond root's own files.
      User = "root";
      Group = "roam";
      RuntimeDirectory = "pi-roam-github"; # root:roam 0750, kept between runs
      RuntimeDirectoryMode = "0750";
      RuntimeDirectoryPreserve = true;
      UMask = "0027";
      CapabilityBoundingSet = "";
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      PrivateDevices = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_INET6"
        "AF_UNIX"
      ];
      SystemCallArchitectures = "native";
    };
  };
  systemd.timers.pi-roam-github-token = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "1min";
      OnUnitActiveSec = "45min"; # tokens last 1 h
    };
  };

  # The home's layout (see the top), and roam's git and jj identity and credentials (links to the
  # store: agents can't edit them in place).
  systemd.tmpfiles.rules = [
    "d ${home}/plugins 0700 roam roam -"
    "d ${home}/archive-browser 0700 roam roam -"
    "d ${home}/archive-backends 0700 roam roam -"
    "d ${home}/arr-stack 0700 roam roam -"
    "d ${home}/esphome 0700 roam roam -"
    "d ${home}/security-watch 0700 roam roam -"
    "d ${home}/projects 0700 roam roam -"
    "d ${home}/.config 0700 roam roam -"
    "d ${home}/.config/house 0700 roam roam -"
    "d ${home}/.config/git 0700 roam roam -"
    "L+ ${home}/.config/git/config - - - - ${gitConfig}"
    "d ${home}/.config/jj 0700 roam roam -"
    "L+ ${home}/.config/jj/config.toml - - - - ${jjConfig}"
  ];

  # The Home Assistant folder's own working copy shows what runs: the HA box commits its /config
  # (UI changes and .storage included) to GitHub several times a day, and this moves the folder to the
  # newest main, so every HA session starts with the current config. Edits happen only in jj
  # workspaces (changes/<slug>, one per pull request); in the folder's VM the working copy is
  # read-only (roam-vms.nix). A working copy someone edited anyway is left alone and logged.
  systemd.services.pi-roam-ha-live = {
    description = "Move Pi Roam's Home Assistant folder to the newest main";
    after = [ "pi-roam-github-token.service" ];
    unitConfig.ConditionPathIsDirectory = "${haFolder}/.jj";
    environment.HOME = home;
    path = [
      pkgs.jujutsu
      pkgs.git # jj git fetch runs git, with roam's credential helper (the App token)
    ];
    script = ''
      cd ${haFolder}
      jj() { command jj --no-pager --color=never "$@"; }
      jj git fetch --quiet
      at=$(jj log --no-graph -r @ -T 'if(empty && description == "", "clean", "edited")')
      if [ "$at" != clean ]; then
        echo "the working copy holds edits (jj st); not moving it" >&2
        exit 0
      fi
      if [ "$(jj log --no-graph -r @- -T commit_id)" != "$(jj log --no-graph -r main@origin -T commit_id)" ]; then
        jj new --quiet main@origin
        echo "now at $(jj log --no-graph -r @- -T 'commit_id.short() ++ " " ++ description.first_line()')"
      fi
    '';
    serviceConfig = {
      Type = "oneshot";
      User = "roam";
      Group = "roam";
      UMask = "0077";
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ReadWritePaths = [ haFolder ];
      PrivateTmp = true;
    };
  };
  systemd.timers.pi-roam-ha-live = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "5min";
      OnUnitActiveSec = "15min";
    };
  };

  systemd.services.pi-roam = {
    description = "Pi Roam agent server";
    documentation = [ "https://pi.dev/roam" ];
    after = [
      "network-online.target"
      "pi-roam-github-token.service"
    ];
    wants = [
      "network-online.target"
      "pi-roam-github-token.service"
    ];
    wantedBy = [ "multi-user.target" ];
    # What agents in local sessions use; the folder VMs bring their own.
    path = with pkgs; [
      roam
      bashInteractive
      coreutils
      findutils
      gnugrep
      gnused
      gawk
      diffutils
      gnutar
      gzip
      xz
      unzip
      which
      file
      procps
      # What agents expect on any Linux: hostname, ss and ip, findmnt and setsid, getent, perl.
      hostname
      iproute2
      util-linux
      getent
      perl
      roamNode
      git
      jujutsu
      openssh
      ghWithToken
      curl
      jq
      ripgrep
      fd
      sqlite
      python3
      uv
      config.nix.package
    ];
    environment = {
      HOME = home;
      # nix-shell -p / `#!/usr/bin/env nix-shell`, as for the user units (user-services.nix).
      NIX_PATH = lib.concatStringsSep ":" config.nix.nixPath;
      # Python wheels with native code (pandas, numpy) need libstdc++, which nix-ld (base.nix) gives only
      # to programs not built by Nix: so uv takes its own Python, not the one on PATH. As in
      # roam/archive-browser.nix.
      UV_PYTHON_PREFERENCE = "only-managed";
    };
    serviceConfig = {
      Type = "forking";
      GuessMainPID = false;
      User = "roam";
      Group = "roam";
      WorkingDirectory = home;
      ExecStart = "${lib.getExe roam} start --port ${toString port}";
      ExecStop = "${lib.getExe roam} stop --wait 20";
      Restart = "on-failure";
      RestartSec = 5;
      TimeoutStopSec = 40;
      LimitNOFILE = 65536;
      UMask = "0077";

      # Agents run here as `roam`: keep them out of the rest of the box.
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ReadWritePaths = [ home ];
      # /home: an empty tmpfs, except /home/pi = roam's home (the container's paths, see the top).
      ProtectHome = "tmpfs";
      BindPaths = [ "${home}:/home/pi" ];
      PrivateTmp = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      RestrictSUIDSGID = true;
      LockPersonality = true;
    };
  };
}
