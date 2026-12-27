# nas: base system. Locale, nix, swap/tmp, logging, SMART monitoring, tooling, sops keys.
# Deliberately does NOT import hosts/common.nix: that is a desktop profile (NetworkManager,
# audio, flatpak, a firefox, ...). The locale block below follows its pattern.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  # smartd runs this (-M exec) when a disk needs attention, and waits for it. It only does so for
  # a problem (health check failing, pending/uncorrectable sectors, a growing error log, a disk it
  # can no longer open, ...) or an explicit `-M test`, once per problem and disk (the -M once
  # default), so every call is worth a push: to the journal (`journalctl -p crit -t smartd-notify`)
  # and to Jona's phone. DEVICEINFO carries model and serial, the only stable name of a bay here.
  # nas-notify never fails and gives up after a few seconds, so smartd is never held up.
  smartdNotify = pkgs.writeShellScript "smartd-notify" ''
    msg="$SMARTD_FAILTYPE on $SMARTD_DEVICESTRING''${SMARTD_DEVICEINFO:+ ($SMARTD_DEVICEINFO)}: $SMARTD_MESSAGE"
    ${pkgs.util-linux}/bin/logger -t smartd-notify -p daemon.crit -- "$msg" || true
    ${config.nas.notify.command} "NAS SMART: $SMARTD_FAILTYPE" "$msg" || true
    exit 0
  '';

  # The gate a freshly installed generation must pass before systemd-boot stops counting its
  # boot attempts (see "Headless recovery" below). It judges only what a bad GENERATION can
  # break; the environment must not trip it, or a router that is still booting after a power
  # cut would reboot-loop the NAS. The *_WAIT variables exist for the VM test.
  bootHealth = pkgs.writeShellScript "nas-boot-health" ''
    export PATH=${
      lib.makeBinPath [
        pkgs.coreutils
        pkgs.gnugrep
        pkgs.iproute2
        config.systemd.package
      ]
    }
    fail() { echo "boot health check failed: $*" >&2; exit 1; }

    # sshd is the way back in: a generation without it is worse than one that does not boot.
    for _ in $(seq ''${HEALTH_SSHD_WAIT:-120}); do
      systemctl is-active --quiet sshd.service && break
      sleep 1
    done
    systemctl is-active --quiet sshd.service || fail "sshd is not active"

    # lan0 must have its address, but only if there is a cable to judge by: no carrier means
    # the router or switch is off (or the cable is out), which no generation can fix.
    for _ in $(seq ''${HEALTH_CARRIER_WAIT:-60}); do
      [ "$(cat /sys/class/net/lan0/carrier 2>/dev/null)" = 1 ] && break
      sleep 1
    done
    if [ "$(cat /sys/class/net/lan0/carrier 2>/dev/null)" = 1 ]; then
      for _ in $(seq ''${HEALTH_ADDRESS_WAIT:-60}); do
        ip -4 -o addr show dev lan0 | grep -q ' inet ' && exit 0
        sleep 1
      done
      fail "lan0 has carrier but no IPv4 address"
    fi
    echo "lan0 has no carrier, not judging the network"
  '';
in
{
  imports = [ ./notify.nix ]; # smartd's alerts

  # ── Locale ──────────────────────────────────────────────────────────────────────────────────
  time.timeZone = "Europe/Berlin";
  i18n.defaultLocale = "en_US.UTF-8";
  i18n.extraLocaleSettings = {
    LC_ADDRESS = "de_DE.UTF-8";
    LC_IDENTIFICATION = "de_DE.UTF-8";
    LC_MEASUREMENT = "de_DE.UTF-8";
    LC_MONETARY = "de_DE.UTF-8";
    LC_NAME = "de_DE.UTF-8";
    LC_NUMERIC = "de_DE.UTF-8";
    LC_PAPER = "de_DE.UTF-8";
    LC_TELEPHONE = "de_DE.UTF-8";
    LC_TIME = "de_DE.UTF-8";
  };

  # ── Nix ─────────────────────────────────────────────────────────────────────────────────────
  nix.settings = {
    experimental-features = [
      "nix-command"
      "flakes"
    ];
    # root only, on purpose: a trusted user can change any nix setting, which is root in all but
    # name. Deploys log in as root (deploy-rs) anyway.
    trusted-users = [ "root" ];
    auto-optimise-store = true;
    # claude-code comes from numtide's llm-agents flake on this box. Added system-wide because
    # jonaa is not a trusted user and so cannot add substituters himself.
    substituters = [ "https://cache.numtide.com" ];
    trusted-public-keys = [ "niks3.numtide.com-1:DTx8wZduET09hRmMtKdQDxNNthLQETkc/yaX7M4qK0g=" ];
  };
  nix.gc = {
    automatic = true;
    dates = "weekly";
    options = "--delete-older-than 14d";
  };

  # jonaa's projects run uv-managed CPython builds and prebuilt node binaries; both expect an
  # FHS dynamic loader that NixOS does not have.
  programs.nix-ld.enable = true;

  # ── Memory, swap, tmp ───────────────────────────────────────────────────────────────────────
  # zram first (priority 100); the 8 GiB swapfile from disko.nix only catches what zram cannot.
  zramSwap = {
    enable = true;
    algorithm = "zstd";
    memoryPercent = 50;
    priority = 100;
  };
  boot.tmp = {
    useTmpfs = true;
    tmpfsSize = "8G"; # 32 GiB box; keeps scratch writes off the NVMe and the HDDs
  };

  # NixOS already raises inotify instances far past UGOS's 512. UGOS also raised max_user_watches
  # to 2M for the directory watchers in the container stack (Jellyfin, Sonarr, Radarr, Immich:
  # root in the containers, so one shared per-uid budget over a ~30 TB library); NixOS' default
  # is 524288. Priority 900 beats NixOS' mkDefault but yields to any plain definition elsewhere.
  boot.kernel.sysctl."fs.inotify.max_user_watches" = lib.mkOverride 900 2000000;

  # ── Logging, housekeeping ───────────────────────────────────────────────────────────────────
  services.journald.settings.Journal.SystemMaxUse = "2G"; # /var/log is its own subvolume
  services.fstrim.enable = true;

  # ── Headless recovery ───────────────────────────────────────────────────────────────────────
  # No monitor, no keyboard: every way a boot can go wrong should end in a reboot or in a
  # generation that is known to work, never in a prompt nobody sees.
  #
  # Stage 2: a failed mount must not drop to a root-password prompt on the console; keep
  # booting, so sshd comes up and the fault can be fixed remotely. (The pools hang off
  # nas-pools.target, not local-fs.target, and their consumers have Requisite+After on them,
  # never RequiresMountsFor=; see storage.nix.)
  systemd.enableEmergencyMode = false;
  # Kernel panic: reboot after 10 s (a hang is the hardware watchdog's job, hardware.nix).
  boot.kernelParams = [ "panic=10" ];
  # Stage 1 (root cannot be mounted): a shell on the PHYSICAL console, no password. A password
  # hash here would sit in the world-readable store, and whoever stands at the console can pull
  # the disks anyway.
  boot.initrd.systemd.emergencyAccess = true;
  # Automatic boot assessment. A newly installed generation gets `tries` boot attempts; one that
  # does not reach boot-complete.target (below) in any of them is skipped on the next boot in
  # favour of the previous generation. Blessed generations are never counted, so this cannot
  # loop on a running system. The health unit is only pulled in while an entry is on trial.
  boot.loader.systemd-boot.bootCounting = {
    enable = true;
    tries = 3;
  };
  systemd.services.nas-boot-health = {
    description = "Boot health gate (sshd up, lan0 addressed) for boot counting";
    requiredBy = [ "boot-complete.target" ];
    before = [ "boot-complete.target" ];
    after = [
      "sshd.service"
      "systemd-networkd.service"
    ];
    # It judges a boot, so a switch leaves it alone. Rerunning it restarts boot-complete.target and with
    # it systemd-bless-boot, which fails on an entry that is blessed already: the switch exits 4.
    restartIfChanged = false;
    # A failed check reboots, which uses up one try; after `tries` the entry is skipped.
    unitConfig.FailureAction = "reboot";
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      TimeoutStartSec = "300s";
      ExecStart = bootHealth;
    };
  };

  # ── SMART ───────────────────────────────────────────────────────────────────────────────────
  # All disks (DEVICESCAN). -n standby: skip the periodic check while a disk sleeps, so SMART
  # never spins up an idle HDD. No scheduled self-tests and no setting changes (-a only).
  services.smartd = {
    enable = true;
    autodetect = true;
    # Replace the module's own wall/mail notifier with the journal + push one above.
    notifications = {
      mail.enable = false;
      wall.enable = false;
    };
    defaults.monitored = "-a -n standby,q -m <nomailer> -M exec ${smartdNotify}";
  };

  # ── Access ──────────────────────────────────────────────────────────────────────────────────
  security.sudo.wheelNeedsPassword = true;

  # sops decrypts with the host's SSH key: the UGOS ed25519 host key is carried over at install
  # (its age recipient is in .sops.yaml). Age only: no GPG, so the RSA key must not be imported
  # as a GPG key either (sops-nix does that by default when sshd has an RSA host key).
  sops.age.sshKeyPaths = [ "/etc/ssh/ssh_host_ed25519_key" ];
  sops.gnupg.sshKeyPaths = [ ];

  environment.systemPackages = with pkgs; [
    # daily driving
    vim
    git
    jujutsu
    htop
    btop
    tmux
    zellij
    fd
    ripgrep
    jq
    curl
    wget
    rsync
    python3
    uv
    nodejs_22
    gh
    # hardware and disks
    smartmontools
    nvme-cli
    hdparm
    lm_sensors
    pciutils
    usbutils
    iotop
    sysstat
    ethtool
    tcpdump
    dmidecode
    btrfs-progs
    mdadm
    lvm2
    # backup and secrets
    restic
    sops
    ssh-to-age
    # iGPU: intel_gpu_top, vainfo
    intel-gpu-tools
    libva-utils
    # (ugreen-btrfs-progs is deliberately NOT here: its --ugacl flag is a one-shot phase-4 tool
    # and a foot-gun on a running system. The dry-run and installer images carry it.)
  ];
}
