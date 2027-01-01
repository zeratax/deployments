# One VM for a Pi Roam folder: a function from the folder's profile to a NixOS module. The profiles are
# the files beside this one; how it all works: ../roam-vms.nix.
{
  name, # the VM: roam-<short>, at most 12 characters (its tap is vm-<name>, 15 at most)
  net, # its number: network 10.77.<net>.0/30, SSH on 127.0.0.1:2200+<net>; 1-9, unique
  vcpu ? 2,
  mem ? 2560, # MB; never exactly 2048, QEMU hangs there
  storeOverlaySize ? 8192, # MB, sparse: what Nix fetches and builds in the VM
  cacheSize ? 4096, # MB, sparse: ~/.cache
  githubRepos ? [ ], # zeratax/<repo>: contents and pull requests, write; CI results, read; none: no token
  githubList ? null, # instead of githubRepos: a file on the NAS with a line `repo <name>` for each, read at every mint
  lan ? [ ], # [ { host = "192.168.…"; ports = [ … ]; } ], TCP; the rest of the LAN is closed
  authorizedKeys, # public keys that sign in as pi, Roam's SSH host for this folder
  shares, # the folder and its notes, from `{ roamHome, vault }`
  prepareDescription ? "Host key for VM ${name}",
  prepareExtra ? "", # shell, run on the NAS as root before each start
  guestTmpfiles ? [ ], # tmpfiles rules in the VM
  guest ? { }, # more NixOS configuration for the VM
  devShells ? [ ], # folders in the VM whose flake's dev shell every command there gets (./dev-shell.nix)
  bootSeconds ? 120, # a start without sshd after this long is hung
  retrySeconds ? 3600, # between two starts once 3 in a row hung
}:
{
  config,
  lib,
  pkgs,
  inputs,
  piRoamGithub,
  ...
}:
let
  roamHome = "/var/lib/pi-roam"; # pi-roam.nix
  vault = "${roamHome}/atlas"; # pi-roam-vault.nix: the idmapped mount of jonaa's vault
  # Every folder VM: the vault-wide friction log, read-write (every session can always write down what
  # got in its way), at the path main sessions use; its template read-only.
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
  stateDir = "${config.microvm.stateDir}/${name}"; # host key, disk images
  hungDir = "/run/roam-vm-hung"; # root:roam 0750: per VM, how often its start hung and the last such console
  runDir = "/run/${name}"; # root:roam 0750: the GitHub token and what prepareExtra puts there
  tap = "vm-${name}";
  mac = "02:00:0a:4d:0${toString net}:02";
  hostIp = "10.77.${toString net}.1";
  vmIp = "10.77.${toString net}.2";
  sshPort = 2200 + net;
  idleMinutes = 30;
  dropCacheMinutes = 5; # idle minutes before the VM gives its page cache back
  uid = 1120; # roam's (pi-roam.nix)

  # Without repositories no token at all: a request that names none could get every repository.
  hasRepos = githubRepos != [ ] || githubList != null;
  tokenRequest = builtins.toJSON {
    repositories = githubRepos;
    permissions = {
      contents = "write";
      pull_requests = "write";
      # CI results of its pull requests. The App must have a permission before it is named here: GitHub
      # refuses the whole request otherwise, and the VMs get no token.
      checks = "read";
      statuses = "read";
      actions = "read";
    };
  };

  # With githubList: the same request for the repositories on it; an empty list takes the token away.
  mintListed = pkgs.writeShellScript "${name}-github-token" ''
    set -eu
    repos=$(${lib.getExe pkgs.jq} -cRn '[inputs | capture("^repo\\s+(?<name>[A-Za-z0-9._-]+)\\s*$").name] | unique' <"$CREDENTIALS_DIRECTORY/list")
    echo "repositories: $repos"
    if [ "$repos" = "[]" ]; then
      ${pkgs.coreutils}/bin/rm -f "$RUNTIME_DIRECTORY/token"
      exit 0
    fi
    exec ${lib.getExe piRoamGithub.mintToken} "$(${lib.getExe pkgs.jq} -cn --argjson repos "$repos" \
      --argjson request ${lib.escapeShellArg tokenRequest} '$request + { repositories: $repos }')"
  '';

  # Before each start: the sshd host key (made once, so Roam's trusted key stays valid) and
  # what the folder adds (prepareExtra).
  prepare = pkgs.writeShellScript "${name}-prepare" (
    ''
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
      install -d -m 0750 -o root -g roam ${runDir}
    ''
    + prepareExtra
  );

  # Before each connection goes through: wait for the VM's sshd. A start takes about 12 s; one that hasn't
  # answered after bootSeconds is hung, and nothing inside it can help. So kill QEMU, and systemd starts the VM
  # again (Restart=on-failure). A kill, not a restart: a hung VM ignores the power button until the stop times
  # out (2.5 min), and a stop job closes the socket. After 3 in a row one push, then a try an hour.
  waitForSshd = pkgs.writeShellApplication {
    name = "${name}-wait-sshd";
    runtimeInputs = [
      pkgs.coreutils
      config.systemd.package
    ];
    text = ''
      unit=microvm@${name}.service
      dir=${hungDir}
      count=$dir/${name}.count # hung starts in a row; its mtime: the last kill
      invocation() { systemctl show --property=InvocationID --value "$unit"; }

      vm=$(invocation)
      deadline=$(($(date +%s) + ${toString bootSeconds}))
      while [ "$(date +%s)" -lt "$deadline" ]; do
        if timeout 1 ${pkgs.bash}/bin/bash -c '</dev/tcp/${vmIp}/22' 2>/dev/null; then
          rm -f "$count"
          exit 0
        fi
        sleep 1
      done
      echo "VM ${name}: no sshd on ${vmIp}:22 after ${toString bootSeconds} s" >&2

      # Only the start it waited for: not one that a deploy or a person is stopping, or a newer one.
      if [ "$(systemctl show --property=ActiveState --value "$unit")" != active ] || [ "$(invocation)" != "$vm" ]; then
        exit 1
      fi
      install -d -m 0750 -o root -g roam "$dir"
      hung=$(cat "$count" 2>/dev/null || echo 0)
      if [ "$hung" -ge 3 ] && [ $(($(date +%s) - $(stat -c %Y "$count"))) -lt ${toString retrySeconds} ]; then
        exit 1
      fi
      # Its console, for Roam to read: the cause is only there.
      journalctl --quiet --output=short-precise _SYSTEMD_INVOCATION_ID="$vm" --lines=2000 >"$dir/${name}.log" || true
      chgrp roam "$dir/${name}.log"
      chmod 0640 "$dir/${name}.log"
      hung=$((hung + 1))
      echo "$hung" >"$count"
      if [ "$hung" -eq 3 ]; then
        ${config.nas.notify.command} "NAS: VM ${name} hangs at start" \
          "3 starts in a row without SSH. Trying again once an hour. Its console: $dir/${name}.log"
      fi
      echo "VM ${name}: hung ($hung in a row), killing it for a new start" >&2
      systemctl kill --kill-whom=main --signal=KILL "$unit"
      exit 1
    '';
  };

  hostStateVersion = config.system.stateVersion;
in
{
  microvm.vms.${name} = {
    autostart = false; # started by <name>-ssh.socket
    config =
      {
        config,
        lib,
        pkgs,
        ...
      }:
      {
        imports = [ guest ];
        system.stateVersion = hostStateVersion;
        microvm = {
          hypervisor = "qemu";
          inherit vcpu;
          inherit mem; # a ceiling; free page reporting returns freed memory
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
          ]
          ++ shares { inherit roamHome vault; }
          ++ frictionShares;
          # `nix run nixpkgs#…`, `nix develop`: fetched and built paths land here.
          volumes = [
            {
              image = "nix-store-overlay.img";
              mountPoint = "/nix/.rw-store";
              size = storeOverlaySize; # MB, sparse
            }
            {
              # ~ is a tmpfs; this keeps Nix's eval cache, uv's and gh's caches between boots.
              image = "pi-cache.img";
              mountPoint = "/home/pi/.cache";
              size = cacheSize;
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
          openssh.authorizedKeys.keys = authorizedKeys;
        };
        security.sudo.enable = false;
        # No root login and no password anywhere: pi signs in only with the profile's
        # authorizedKeys.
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
          authorizedKeysFiles = lib.mkForce [ "/etc/ssh/authorized_keys.d/%u" ];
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
        # Set by PAM at the SSH login, so Roam's daemon and every command it starts have it.
        environment.sessionVariables = lib.mkIf (devShells != [ ]) {
          BASH_ENV = "${import ./dev-shell.nix {
            inherit pkgs;
            folders = devShells;
            nix = config.nix.package;
          }}";
        };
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
        ]
        ++ guestTmpfiles;

        # Idle: pi's processes other than sshd and pi-env's daemon, checked every minute.
        # Names as the kernel cuts them, to 15 characters: Roam starts its daemon as pi-env-<hash>, and
        # dbus-broker(-launch) stays behind once something used pi's user bus.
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
            busy=$(ps -u pi -o comm= | grep -v -x -E 'sshd|sshd-session|sshd-auth|pi-env(-[0-9a-f]+)?|dbus-broker(-lau)?|systemd|\(sd-pam\)' | sort | uniq -c | tr -s ' \n' ' ')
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

  # The VM's own GitHub token, for its repositories only.
  systemd.services."${name}-github-token" = lib.mkIf hasRepos {
    description = "GitHub App token for VM ${name} (${
      if githubList != null then "the listed repositories" else lib.concatStringsSep ", " githubRepos
    } only)";
    unitConfig = lib.mkIf (githubList != null) { ConditionPathExists = githubList; };
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    onFailure = [ config.nas.notify.onFailure ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart =
        if githubList != null then
          mintListed
        else
          "${lib.getExe piRoamGithub.mintToken} ${lib.escapeShellArg tokenRequest}";
      # systemd reads the list: root without capabilities can't look into roam's home.
      LoadCredential = lib.mkIf (githubList != null) [ "list:${githubList}" ];
      User = "root"; # to read the App's 0400 key; no capabilities
      Group = "roam";
      RuntimeDirectory = name; # runDir, kept between runs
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
  systemd.timers."${name}-github-token" = lib.mkIf hasRepos {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "1min";
      OnUnitActiveSec = "45min"; # tokens last 1 h
    };
  };

  systemd.paths."${name}-github-token" = lib.mkIf (githubList != null) {
    wantedBy = [ "paths.target" ];
    pathConfig.PathChanged = githubList;
  };

  systemd.services."${name}-prepare" = {
    description = prepareDescription;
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

  systemd.services."microvm-virtiofsd@${name}".unitConfig = {
    # Never share the empty directory under the vault's mount point.
    RequiresMountsFor = [ vault ];
    # The daemons serve one run of the VM. An idle VM's own poweroff is no stop job, so they stayed, the next
    # start failed on them, and the connection that asked for it was cut; only the second start worked.
    StopWhenUnneeded = true;
  };

  systemd.services."microvm@${name}" = {
    wants = lib.optional hasRepos "${name}-github-token.service";
    after = lib.optional hasRepos "${name}-github-token.service";
    # The template restarts always; here a poweroff (idle) is the VM's own decision.
    serviceConfig.Restart = "on-failure";
  };

  # Start on first use (see ../roam-vms.nix).
  systemd.sockets."${name}-ssh" = {
    description = "SSH into VM ${name} for Pi Roam (starts it)";
    wantedBy = [
      "sockets.target"
      "microvm@${name}.service" # see partOf
    ];
    listenStreams = [ "127.0.0.1:${toString sshPort}" ];
    # Whoever stops or restarts the VM's unit, a deploy above all, closes the socket until the VM starts
    # again (wantedBy). Roam reconnects at once: while the VM stops, that called off the stop of its
    # virtiofsd, the VM started on daemons that were ending and died, and the proxy with it: a failed
    # unit, and the deploy was rolled back (tests/roam-vm-switch.nix). An idle VM's own poweroff is no
    # stop job, so the socket stays open then.
    partOf = [ "microvm@${name}.service" ];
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
      ExecStartPre = "+${lib.getExe waitForSshd}"; # as root: it may kill the VM
      ExecStart = "${pkgs.systemd}/lib/systemd/systemd-socket-proxyd ${vmIp}:22";
      TimeoutStartSec = bootSeconds + 30;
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

  # What the VM may reach: the internet and `lan`. Recreated with every firewall start, like crowdsec.nix.
  networking.firewall.extraCommands = ''
    iptables -w -t mangle -N ${name} 2>/dev/null || iptables -w -t mangle -F ${name}
    iptables -w -t mangle -D PREROUTING -i ${tap} -j ${name} 2>/dev/null || true
    iptables -w -t mangle -I PREROUTING -i ${tap} -j ${name}
    iptables -w -t mangle -A ${name} ! -s ${vmIp} -j DROP
    iptables -w -t mangle -A ${name} -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN
  ''
  + lib.concatMapStrings (d: ''
    iptables -w -t mangle -A ${name} -d ${d.host} -p tcp -m multiport --dports ${
      lib.concatMapStringsSep "," toString d.ports
    } -j RETURN
  '') lan
  + ''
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
