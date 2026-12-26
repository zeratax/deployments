# nas: VMs that Pi Roam's folders work in (microvm.nix), so a folder's agents run their commands
# in a machine of their own instead of as `roam` on the NAS (design: vault "hosts/nas/Pi Roam on
# NixOS"). Try-out: one VM, roam-ha, for the "Home Assistant" folder.
#
# How Roam uses it: an SSH host in the folder's Settings (Host 127.0.0.1, Port 2201, User pi,
# "Pi's key"; its public key goes into /var/lib/microvms/roam-ha/ssh/authorized_keys). At first use the server
# copies pi-env's daemon onto the VM; the agents' tools, terminals and Files then run there, while
# sessions, plugins and MCP server things stay in Roam. MCP requests leave from the machine a
# session works on, so the VM itself reaches the HA box (ports below).
#
# - Starts on first use: roam-ha-ssh.socket listens on 127.0.0.1:2201; a connection starts
#   microvm@roam-ha and proxies to its sshd. Roam keeps its connection to a machine open, so the VM
#   judges idleness itself: nothing of pi's but sshd and pi-env for 30 min ->
#   poweroff. The proxy stops with it (BindsTo) and the socket waits for the next connection.
# - Shares (virtiofs; uid 1120 is roam on the NAS and pi in the VM, so files keep their owner):
#   the folder /home/pi/homeassistant, its working copy read-only (what runs on the HA box), its
#   repository and changes/ (jj workspaces) writable; from the vault, at its paths under ~/atlas,
#   hosts/homeassistant (rw, its AGENTS
#   ro), projects/house-plan (ro) and the friction log AGENTS/friction (rw, every VM); the NAS's
#   /nix/store (ro, with a writable
#   overlay on a disk image, so `nix run` works); /run/roam-ha (ro: the GitHub token, influx.env);
#   the sshd host key and authorized_keys (ro, root's).
# - Network: a routed tap, 10.77.1.0/30, NAT out of lan0. The VM reaches the internet and on the
#   HA box InfluxDB (8086) and HA-MCP (9584), nothing else: not the NAS, the LAN, Docker, the
#   tailnet, no IPv6. Enforced in mangle PREROUTING, before Docker's DNAT and FORWARD's ACCEPT policy.
# - GitHub: the Pi Roam Bot App, with a token of its own limited to home-assistant-config
#   (contents, pull requests), minted on the NAS every 45 min; the App's key never enters the VM.
{
  config,
  lib,
  pkgs,
  inputs,
  piRoamGithub,
  ...
}:
let
  name = "roam-ha";
  roamHome = "/var/lib/pi-roam"; # pi-roam.nix
  haFolder = "${roamHome}/homeassistant"; # the Home Assistant project's folder (pi-roam.nix)
  vault = "${roamHome}/atlas"; # pi-roam-vault.nix: the idmapped mount of jonaa's vault
  # Every folder VM: the vault-wide friction log, read-write (the owner, 2026-12-26: every session can
  # always write down what got in its way), at the path main sessions use; its template read-only.
  frictionShares = [
    {
      tag = "atlas-friction";
      source = "${vault}/AGENTS/friction";
      mountPoint = "/home/pi/atlas/AGENTS/friction";
      proto = "virtiofs";
    }
    {
      tag = "atlas-friction-templates";
      source = "${vault}/AGENTS/friction/templates";
      mountPoint = "/home/pi/atlas/AGENTS/friction/templates";
      proto = "virtiofs";
      readOnly = true;
    }
  ];
  stateDir = "${config.microvm.stateDir}/${name}"; # /var/lib/microvms/roam-ha: host key, disk image
  runDir = "/run/${name}"; # root:roam 0750: token, influx.env
  tap = "vm-${name}";
  mac = "02:00:0a:4d:01:02";
  hostIp = "10.77.1.1";
  vmIp = "10.77.1.2";
  sshPort = 2201;
  haBox = "192.168.178.181";
  haBoxPorts = "8086,9584"; # InfluxDB (the folder's history queries), HA-MCP (its MCP server)
  idleMinutes = 30;
  dropCacheMinutes = 5; # idle minutes before the VM gives its page cache back
  uid = 1120; # roam's (pi-roam.nix)

  tokenRequest = builtins.toJSON {
    repositories = [ "home-assistant-config" ];
    permissions = {
      contents = "write";
      pull_requests = "write";
    };
  };

  # Before each start: the sshd host key (made once, so Roam's trusted key stays valid), the file
  # for Pi's key, and the folder's InfluxDB connection (read-only token) from roam's home.
  prepare = pkgs.writeShellScript "${name}-prepare" ''
    set -eu
    PATH=${
      lib.makeBinPath [
        pkgs.coreutils
        pkgs.openssh
      ]
    }
    install -d -m 0755 -o root -g root ${stateDir}/ssh
    if [ ! -s ${stateDir}/ssh/ssh_host_ed25519_key ]; then
      ssh-keygen -q -t ed25519 -N "" -C ${name} -f ${stateDir}/ssh/ssh_host_ed25519_key
    fi
    [ -e ${stateDir}/ssh/authorized_keys ] || install -m 0644 /dev/null ${stateDir}/ssh/authorized_keys
    chown root:root ${stateDir}/ssh/authorized_keys
    chmod 0644 ${stateDir}/ssh/authorized_keys
    install -d -m 0750 -o root -g roam ${runDir}
    if [ -f ${roamHome}/.config/house/influx.env ]; then
      install -m 0640 -o root -g roam ${roamHome}/.config/house/influx.env ${runDir}/influx.env
    fi
  '';

  waitForSshd = pkgs.writeShellScript "${name}-wait-sshd" ''
    for _ in $(${pkgs.coreutils}/bin/seq 120); do
      if ${pkgs.coreutils}/bin/timeout 1 ${pkgs.bash}/bin/bash -c '</dev/tcp/${vmIp}/22' 2>/dev/null; then
        exit 0
      fi
      ${pkgs.coreutils}/bin/sleep 1
    done
    echo "VM ${name}: no sshd on ${vmIp}:22 after 120 s" >&2
    exit 1
  '';

  hostStateVersion = config.system.stateVersion;
in
{
  imports = [ inputs.microvm.nixosModules.host ];

  microvm.host.installCommand = false; # it would bring a second Nix; the units are enough
  # KSM merges equal pages across VMs and host processes: a timing side channel between them, and
  # nothing to gain with one small VM.
  hardware.ksm.enable = false;
  # microvm.nix installs qemu-bridge-helper (cap_net_admin) with "allow all"; no VM here uses a bridge.
  environment.etc."qemu/bridge.conf".text = "# none: Pi Roam's VMs use routed taps (roam-vms.nix)\n";

  microvm.vms.${name} = {
    autostart = false; # started by roam-ha-ssh.socket
    config =
      { lib, pkgs, ... }:
      {
        system.stateVersion = hostStateVersion;
        microvm = {
          hypervisor = "qemu";
          vcpu = 2;
          mem = 2560; # a ceiling (not 2048: QEMU hangs at exactly 2 GB); free page reporting returns freed memory
          balloon = true;
          interfaces = [
            {
              type = "tap";
              id = tap;
              inherit mac;
            }
          ];
          shares = [
            {
              tag = "ro-store";
              source = "/nix/store";
              mountPoint = "/nix/.ro-store";
              proto = "virtiofs";
              readOnly = true;
            }
            {
              tag = "ssh";
              source = "${stateDir}/ssh";
              mountPoint = "/etc/ssh/roam";
              proto = "virtiofs";
              readOnly = true;
            }
            {
              tag = "run";
              source = runDir;
              mountPoint = "/run/roam";
              proto = "virtiofs";
              readOnly = true;
            }
            # The folder: its working copy is what runs on the HA box, kept at the newest main by
            # pi-roam-ha-live on the NAS, so read-only here; edits only in jj workspaces under
            # changes/. jj needs the repository itself (.jj, and .git: it is colocated) writable.
            {
              tag = "homeassistant";
              source = haFolder;
              mountPoint = "/home/pi/homeassistant";
              proto = "virtiofs";
              readOnly = true;
            }
          ]
          ++ map
            (dir: {
              tag = "homeassistant-${lib.removePrefix "." dir}";
              source = "${haFolder}/${dir}";
              mountPoint = "/home/pi/homeassistant/${dir}";
              proto = "virtiofs";
            })
            [
              ".jj"
              ".git"
              "changes"
            ]
          ++ [
            # The vault (pi-roam-vault.nix: roam's view, so pi writes as jonaa), at the paths main
            # sessions see under ~/atlas. The folder's own notes read-write, all of them (the owner,
            # 2026-12-26: it needs to know about the people too); its AGENTS read-only, mounted over
            # them, because agents follow those instead of checking them; the house plan read-only.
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
          ]
          ++ frictionShares;
          # `nix run nixpkgs#…` (the folder's AGENTS.md uses it for jj): fetched paths land here.
          volumes = [
            {
              image = "nix-store-overlay.img";
              mountPoint = "/nix/.rw-store";
              size = 8192; # MB, sparse
            }
            {
              # ~ is a tmpfs; this keeps Nix's eval cache, uv's and gh's caches between boots.
              image = "pi-cache.img";
              mountPoint = "/home/pi/.cache";
              size = 4096;
            }
          ];
          writableStoreOverlay = "/nix/.rw-store";
        };

        networking = {
          useNetworkd = true;
          useDHCP = false;
          enableIPv6 = false;
          firewall.allowedTCPPorts = [ 22 ];
        };
        systemd.network.networks."10-uplink" = {
          matchConfig.MACAddress = mac;
          address = [ "${vmIp}/30" ];
          gateway = [ hostIp ];
          dns = [
            "9.9.9.9"
            "1.1.1.1"
          ];
          networkConfig = {
            LinkLocalAddressing = "no";
            IPv6AcceptRA = false;
          };
        };

        users.mutableUsers = false;
        users.groups.pi.gid = uid;
        users.users.pi = {
          isNormalUser = true;
          inherit uid;
          group = "pi";
          home = "/home/pi";
          shell = pkgs.bashInteractive;
        };
        security.sudo.enable = false;
        # No root login and no password anywhere: pi signs in only with Pi's key, from the shared
        # authorized_keys file, which NixOS doesn't see.
        users.allowNoPasswordLogin = true;

        services.openssh = {
          enable = true;
          hostKeys = [
            {
              path = "/etc/ssh/roam/ssh_host_ed25519_key";
              type = "ed25519";
            }
          ];
          authorizedKeysInHomedir = false;
          authorizedKeysFiles = lib.mkForce [ "/etc/ssh/roam/authorized_keys" ];
          settings = {
            PasswordAuthentication = false;
            KbdInteractiveAuthentication = false;
            PermitRootLogin = "no";
            AllowUsers = [ "pi" ];
            AllowAgentForwarding = false;
            X11Forwarding = false;
          };
        };

        # What the agents use, as in the pi-roam service (pi-roam.nix), with jj and Nix of their own.
        environment.systemPackages = with pkgs; [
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
          git
          jujutsu
          openssh
          (piRoamGithub.mkGh "/run/roam/token")
          curl
          jq
          ripgrep
          fd
          sqlite
          python3
          uv
        ];
        environment.etc.gitconfig.source = piRoamGithub.mkGitConfig "/run/roam/token";
        nix.settings.experimental-features = [
          "nix-command"
          "flakes"
        ];
        # The NAS's own nixpkgs as a locked github: reference. Nix 2.35 re-hashes a `path:` input
        # (even with narHash) on every call, 40k files over virtiofs: 25 s per `nix run`. A locked
        # github: input is looked up by its store path instead (valid here through nix.nixPath),
        # without network; with the eval cache on ~/.cache, `nix run` takes about 1 s (measured
        # 2026-12-26; the first evaluation after a nixpkgs update still takes ~20 s).
        nix.registry.nixpkgs.to = {
          type = "github";
          owner = "NixOS";
          repo = "nixpkgs";
          inherit (inputs.nixpkgs-nas) rev narHash lastModified;
        };
        nix.nixPath = [ "nixpkgs=${inputs.nixpkgs-nas}" ]; # not pkgs.path: that is a second copy
        systemd.tmpfiles.rules = [
          "d /home/pi/.cache 0755 pi pi -"
          "d /home/pi/.config 0755 pi pi -"
          "d /home/pi/.config/jj 0755 pi pi -"
          "L+ /home/pi/.config/jj/config.toml - - - - ${piRoamGithub.jjConfig}"
          "d /home/pi/.config/house 0755 pi pi -"
          "L+ /home/pi/.config/house/influx.env - - - - /run/roam/influx.env"
        ];

        # Idle: pi's processes other than sshd and pi-env's daemon, checked every minute.
        # auto-deploy.nix reads its "busy: " and "page cache dropped" lines from this VM's console
        # (the NAS journal) to tell whether a deploy may restart the VM: keep those words.
        systemd.services.roam-idle = {
          description = "Power off when nothing of pi's has run for ${toString idleMinutes} min";
          path = with pkgs; [
            procps
            coreutils
            gnugrep
            gawk
            systemd
          ];
          serviceConfig.Type = "oneshot";
          script = ''
            last=/run/roam-idle.busy-at
            seen=/run/roam-idle.seen
            dropped=/run/roam-idle.dropped
            [ -e $last ] || touch $last
            busy=$(ps -u pi -o comm= | grep -v -x -E 'sshd|sshd-session|sshd-auth|pi-env|systemd|\(sd-pam\)' | sort | uniq -c | tr -s ' \n' ' ')
            if [ -n "''${busy// /}" ]; then
              touch $last
              rm -f $dropped
              if [ "$busy" != "$(cat $seen 2>/dev/null)" ]; then
                echo "busy: $busy"
                printf '%s' "$busy" >$seen
              fi
              exit 0
            fi
            rm -f $seen
            idle=$(( ($(date +%s) - $(stat -c %Y $last)) / 60 ))
            # The page cache (nixpkgs, the shares) is what keeps the VM's RAM on the NAS: free page
            # reporting returns only free pages. Dropped once per idle spell.
            if [ "$idle" -ge ${toString dropCacheMinutes} ] && [ ! -e $dropped ]; then
              sync
              echo 3 >/proc/sys/vm/drop_caches
              touch $dropped
              echo "idle $idle min: page cache dropped ($(free -m | awk '/Mem/ {print $3}') MB in use)"
            fi
            if [ "$idle" -ge ${toString idleMinutes} ]; then
              echo "nothing of pi's has run for $idle min: powering off"
              systemctl poweroff
            fi
          '';
        };
        systemd.timers.roam-idle = {
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnBootSec = "1min";
            OnUnitActiveSec = "1min";
          };
        };
        # The VM's log goes to its serial console, i.e. into the NAS's journal (journalctl -u microvm@roam-ha).
        services.journald.settings.Journal = {
          ForwardToConsole = "yes";
          MaxLevelConsole = "info";
        };
        documentation.enable = false;
      };
  };

  # The VM's own GitHub token (and the influx.env copy, refreshed with it).
  systemd.services."${name}-github-token" = {
    description = "GitHub App token for VM ${name} (home-assistant-config only)";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    onFailure = [ config.nas.notify.onFailure ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${lib.getExe piRoamGithub.mintToken} ${lib.escapeShellArg tokenRequest}";
      User = "root"; # to read the App's 0400 key; no capabilities
      Group = "roam";
      RuntimeDirectory = name; # /run/roam-ha, root:roam 0750, kept between runs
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
  systemd.timers."${name}-github-token" = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "1min";
      OnUnitActiveSec = "45min"; # tokens last 1 h
    };
  };

  systemd.services."${name}-prepare" = {
    description = "Host key, Pi's key file and influx.env for VM ${name}";
    before = [
      "microvm-virtiofsd@${name}.service"
      "microvm@${name}.service"
    ];
    requiredBy = [ "microvm@${name}.service" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = prepare;
    };
  };

  # Never share the empty directory under the vault's mount point.
  systemd.services."microvm-virtiofsd@${name}".unitConfig.RequiresMountsFor = [ vault ];

  systemd.services."microvm@${name}" = {
    wants = [ "${name}-github-token.service" ];
    after = [ "${name}-github-token.service" ];
    # The template restarts always; here a poweroff (idle) is the VM's own decision.
    serviceConfig.Restart = "on-failure";
  };

  # Start on first use (see the top).
  systemd.sockets."${name}-ssh" = {
    description = "SSH into VM ${name} for Pi Roam (starts it)";
    wantedBy = [ "sockets.target" ];
    listenStreams = [ "127.0.0.1:${toString sshPort}" ];
  };
  systemd.services."${name}-ssh" = {
    description = "Proxy to VM ${name}'s sshd";
    requires = [ "${name}-ssh.socket" ];
    bindsTo = [ "microvm@${name}.service" ];
    after = [
      "${name}-ssh.socket"
      "microvm@${name}.service"
    ];
    serviceConfig = {
      ExecStartPre = waitForSshd;
      ExecStart = "${pkgs.systemd}/lib/systemd/systemd-socket-proxyd ${vmIp}:22";
      TimeoutStartSec = 150;
      DynamicUser = true;
      PrivateTmp = true;
      ProtectHome = true;
      NoNewPrivileges = true;
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_UNIX"
      ];
    };
  };

  # The NAS's end of the tap, whenever the VM runs; no IPv6 on it.
  systemd.network.networks."30-${tap}" = {
    matchConfig.Name = tap;
    address = [ "${hostIp}/30" ];
    networkConfig = {
      ConfigureWithoutCarrier = true;
      LinkLocalAddressing = "no";
      IPv6AcceptRA = false;
    };
    linkConfig.RequiredForOnline = "no";
  };

  # What the VM may reach (see the top). Recreated with every firewall start, like crowdsec.nix.
  networking.firewall.extraCommands = ''
    iptables -w -t mangle -N ${name} 2>/dev/null || iptables -w -t mangle -F ${name}
    iptables -w -t mangle -D PREROUTING -i ${tap} -j ${name} 2>/dev/null || true
    iptables -w -t mangle -I PREROUTING -i ${tap} -j ${name}
    iptables -w -t mangle -A ${name} ! -s ${vmIp} -j DROP
    iptables -w -t mangle -A ${name} -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN
    iptables -w -t mangle -A ${name} -d ${haBox} -p tcp -m multiport --dports ${haBoxPorts} -j RETURN
    iptables -w -t mangle -A ${name} -m addrtype --dst-type LOCAL -j DROP
    for net in 0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12 192.168.0.0/16 224.0.0.0/3; do
      iptables -w -t mangle -A ${name} -d "$net" -j DROP
    done
    ip6tables -w -t mangle -D PREROUTING -i ${tap} -j DROP 2>/dev/null || true
    ip6tables -w -t mangle -I PREROUTING -i ${tap} -j DROP
    iptables -w -t nat -D POSTROUTING -s ${vmIp} -o lan0 -j MASQUERADE 2>/dev/null || true
    iptables -w -t nat -A POSTROUTING -s ${vmIp} -o lan0 -j MASQUERADE
  '';
  networking.firewall.extraStopCommands = ''
    iptables -w -t nat -D POSTROUTING -s ${vmIp} -o lan0 -j MASQUERADE 2>/dev/null || true
    ip6tables -w -t mangle -D PREROUTING -i ${tap} -j DROP 2>/dev/null || true
    iptables -w -t mangle -D PREROUTING -i ${tap} -j ${name} 2>/dev/null || true
    iptables -w -t mangle -F ${name} 2>/dev/null || true
    iptables -w -t mangle -X ${name} 2>/dev/null || true
  '';
}
