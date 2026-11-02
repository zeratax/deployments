# The base both RAM-only images share that running UGOS kexecs into: ./default.nix (the
# read-only dry run) and ../installer (the cutover). Everything that keeps such an image from
# doing harm on its own lives here; what an image may do on purpose lives in its procedure.
#
# Safety layers, outermost first (the dry run adds its RAM overlays on top, the installer its
# write allowlist; see their headers):
#  1. udev sets every sd*/nvme* disk and partition read-only (BLKROSET) the moment it appears,
#     in the initrd and in stage 2; the kernel then refuses user-space writes (EPERM). The
#     flag does NOT stop writes issued by md/dm (the block layer only warns).
#  2. Nothing assembles or activates on its own: no swraid (no md udev rules), LVM event
#     activation off, empty auto_activation_volume_list, metadata_read_only, and a device
#     filter that only lets LVM see md devices. No fileSystems, no swap, no fstrim.
#  3. Escape hatches: hardware watchdog (armed again from the initrd: UGOS's it87_wdt stops it
#     at the kexec, so the jump itself and early boot are not covered), job timeouts on the
#     boot targets, dead-man timers, thermal guard (heat and lost sensors), panic=30, and the
#     power button (a short press reboots, if NixOS sees the button at all). Anything that
#     powers the box off, or a hang before the initrd arms the watchdog, needs a human.
#     An image may hold the dead-man and the thermal guard off (nasKexec.holdDir): the
#     installer does once a reboot would no longer land in a known state.
{
  config,
  lib,
  pkgs,
  modulesPath,
  ...
}:
let
  cfg = config.nasKexec;
  facts = import ./facts.nix;
  blockdev = lib.getExe' pkgs.util-linux "blockdev";

  # BLKROSET on every physical disk and partition as soon as udev sees it ("00-" sorts first,
  # so this RUN precedes any other). Only sd*/nvme* match: loop, ram, zram, dm and md are
  # virtual and stay as the procedure configures them. `run` is what the rule runs.
  roRules =
    run:
    pkgs.writeTextFile {
      name = "${cfg.name}-readonly-udev-rules";
      destination = "/lib/udev/rules.d/00-${cfg.name}-readonly.rules";
      text = ''
        SUBSYSTEM=="block", ACTION=="add|change", KERNEL=="sd*|nvme*", RUN+="${run}"
      '';
    };
  plainRo = "${blockdev} --setro $devnode";

  # Only the iGPU's firmware (DMC/GuC/HuC); all of linux-firmware would bloat the RAM image.
  i915Firmware = pkgs.runCommand "i915-firmware" { } ''
    mkdir -p $out/lib/firmware
    cp -r ${pkgs.linux-firmware}/lib/firmware/i915 $out/lib/firmware/
  '';

  # Dead-man switches and thermal guard, shellchecked at build time. They find the image's
  # facts (DR_NAME, DR_TITLE, DR_HOLD_DIR, the thresholds) in /etc/<name>/facts.env.
  units = pkgs.stdenvNoCC.mkDerivation {
    pname = "nas-kexec-units";
    version = "1";
    src = ./units;
    nativeBuildInputs = [
      pkgs.makeWrapper
      pkgs.shellcheck
    ];
    buildInputs = [ pkgs.bash ];
    dontConfigure = true;
    dontBuild = true;
    doCheck = true;
    checkPhase = ''
      runHook preCheck
      shellcheck --external-sources ./*.sh
      runHook postCheck
    '';
    installPhase =
      let
        wrap = lib.escapeShellArgs [
          "--prefix"
          "PATH"
          ":"
          (lib.makeBinPath (
            with pkgs;
            [
              coreutils
              gnused
              gawk
              gnugrep
              jq
              smartmontools
              util-linux
              config.systemd.package
            ]
          ))
          "--set-default"
          "DR_FACTS"
          "/etc/${cfg.name}/facts.env"
        ];
      in
      ''
        runHook preInstall
        lx=$out/libexec/nas-kexec
        install -Dm755 -t $lx ./*.sh
        patchShebangs --host $lx
        makeWrapper $lx/thermal-guard.sh $out/bin/${cfg.name}-thermal-guard ${wrap}
        makeWrapper $lx/deadman.sh $out/bin/${cfg.name}-deadman ${wrap}
        makeWrapper $lx/deadman-generator.sh $out/bin/${cfg.name}-deadman-generator ${wrap}
        runHook postInstall
      '';
  };

  renderFact =
    k: v:
    if builtins.isList v then
      "${k}=(${lib.concatMapStringsSep " " lib.escapeShellArg v})"
    else
      "${k}=${lib.escapeShellArg v}";
  factsFile = pkgs.writeText "${cfg.name}-facts.env" (
    lib.concatLines (lib.mapAttrsToList renderFact cfg.facts)
  );

  # The facts both images' scripts and units read (lib.sh, the units). Production values from
  # ./facts.nix; an image adds its own and overrides what differs.
  baseFacts = with facts; {
    DR_NAME = cfg.name;
    DR_TITLE = cfg.title;
    DR_HOSTNAME = config.networking.hostName;
    DR_PRODUCT = productName;
    DR_NIC_NAME = nic.name;
    DR_NIC_MAC = nic.mac;
    DR_ADDRESS = nic.address;
    DR_GATEWAY = nic.gateway;
    DR_IPV6_TOKEN = nic.ipv6Token;
    DR_DISKS = map ataId hdds ++ [
      (nvmeId dataNvme)
      (nvmeId systemNvme)
    ];
    DR_DISKS_OPTIONAL = [ (ataId usbDisk) ];
    DR_SYSTEM_DISK = nvmeId systemNvme;
    DR_MD1_UUID = md1.uuid;
    DR_MD1_LEVEL = md1.level;
    DR_MD1_DEVICES = toString md1.devices;
    DR_MD1_MEMBERS = md1.members;
    DR_MD2_UUID = md2.uuid;
    DR_MD2_LEVEL = md2.level;
    DR_MD2_DEVICES = toString md2.devices;
    DR_MD2_MEMBERS = md2.members;
    DR_POOL1_VG = pool1.vg;
    DR_POOL1_LV = pool1.lv;
    DR_POOL1_FSUUID = pool1.fsUuid;
    DR_POOL1_LABEL = pool1.label;
    DR_POOL1_SUBVOLS = toString pool1.subvolumes;
    DR_POOL1_SUBVOL_NAMES = pool1.namedSubvolumes;
    DR_POOL1_SHARES = pool1.shareRoots;
    DR_POOL2_VG = pool2.vg;
    DR_POOL2_LV = pool2.lv;
    DR_POOL2_FSUUID = pool2.fsUuid;
    DR_POOL2_LABEL = pool2.label;
    DR_POOL2_SUBVOLS = toString pool2.subvolumes;
    DR_POOL2_SUBVOL_NAMES = pool2.namedSubvolumes;
    DR_POOL2_SHARES = pool2.shareRoots;
    DR_FLAGS_UGACL = incompatUgacl;
    DR_FLAGS_STOCK = incompatStock;
    DR_USB_LABEL = usbLabel;
    DR_RESTIC_KEY = "docker/restic/backup.key"; # relative to pool2's top level (/volume2)
    DR_RESTIC_ENV = "docker/restic/restic.env";
    DR_RESTIC_SUBDIR = "restic";
    DR_RESTIC_PATHS = resticSamplePaths;
    DR_RESTIC_SAMPLES = "30";
    DR_JONAA = jonaa;
    DR_INGO = ingo;
    DR_WATCHDOG_IDENTITY = watchdogIdentity;
    DR_UPS_USB_ID = upsUsbId;
    DR_AGE_RECIPIENT = ageRecipient; # the system-disk image holds UGOS's secrets
    # dead-man defaults, for the cmdline-override generator
    DR_DEADMAN_ALIVE = cfg.aliveTimeout;
    DR_DEADMAN_CAP = cfg.maxRuntime;
    DR_DEADMAN_RECHECK = cfg.capRecheck;
    DR_DEADMAN_EXTEND_VALID = toString cfg.extendValid;
    # thermal guard
    DR_HWMON_ROOT = "/sys/class/hwmon";
    DR_THERMAL_STATE = "/run/${cfg.name}/thermal.status";
    DR_THERMAL_SENSORS = "/run/${cfg.name}/thermal.sensors"; # every sensor seen this boot
    DR_THERMAL_INTERVAL = "30";
    DR_THERMAL_SAMPLES = "2";
    DR_THERMAL_MISSING_SAMPLES = "10"; # a sensor gone for this many samples reboots too
    DR_THERMAL_LOG_EVERY = "10";
    DR_HDD_MAX = "50";
    DR_NVME_MAX = "80";
    DR_CPU_MAX = "95";
    # The it87 hwmon the thermal guard drives to full speed while it is held (installer).
    DR_FAN_HWMON_GLOB = "/sys/devices/platform/it87.*/hwmon/hwmon*";
  }
  // lib.optionalAttrs (cfg.holdDir != null) { DR_HOLD_DIR = cfg.holdDir; };
in
{
  imports = [
    # The whole system lives in the initrd: tmpfs root + squashfs store, no disk needed.
    (modulesPath + "/installer/netboot/netboot.nix")
    (modulesPath + "/profiles/minimal.nix")
  ];

  options.nasKexec = {
    name = lib.mkOption {
      type = lib.types.strMatching "[a-z]+";
      description = "Prefix of the image's units, files and kernel parameters: <name>-deadman-*.timer, /run/<name>-alive, /etc/<name>/facts.env, <name>.alive=.";
    };
    title = lib.mkOption {
      type = lib.types.str;
      description = "How the image calls itself in wall messages (\"dry run\", \"installer\").";
    };
    facts = lib.mkOption {
      type = with lib.types; attrsOf (either str (listOf str));
      description = "Facts for the scripts, rendered to /etc/<name>/facts.env. Defaults are production (./facts.nix).";
    };
    aliveTimeout = lib.mkOption {
      type = lib.types.str;
      default = "20min";
      description = "Reboot this long after boot unless /run/<name>-alive exists (kernel cmdline: <name>.alive=).";
    };
    maxRuntime = lib.mkOption {
      type = lib.types.str;
      default = "4h";
      description = "Reboot this long after boot unless /run/<name>-extend is fresh (<name>.cap=).";
    };
    extendValid = lib.mkOption {
      type = lib.types.ints.positive;
      default = 7200;
      description = "Seconds a touch of /run/<name>-extend holds the cap off; touch it again to renew.";
    };
    capRecheck = lib.mkOption {
      type = lib.types.str;
      default = "15min";
      description = "After the cap, re-check /run/<name>-extend this often (<name>.cap_recheck=).";
    };
    capGrace = lib.mkOption {
      type = lib.types.ints.positive;
      default = 60;
      description = "Seconds between the cap warning and the reboot (<name>.cap_grace=).";
    };
    holdDir = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = ''
        While this directory holds a file, the dead-man switches and the thermal guard do not
        reboot (each file names a reason). The thermal guard drives the fans to full speed
        instead and keeps warning. null: never held (the dry run: any reboot returns to UGOS).
      '';
    };
    watchdogModule = lib.mkOption {
      type = lib.types.str;
      default = "it87_wdt";
      description = "Hardware watchdog driver, loaded in the initrd so it is /dev/watchdog0 early.";
    };
    kexecWatchdog = lib.mkOption {
      type = lib.types.str;
      default = "10min";
      description = "Launcher default for UGOS's KExecWatchdogUSec. It only covers UGOS's own shutdown: UGOS's it87_wdt stops the timer at the kexec itself.";
    };
    roRun = lib.mkOption {
      type = lib.types.str;
      default = plainRo;
      description = "What the stage-2 read-only udev rule runs for a new or changed disk ($devnode). The initrd always runs plain BLKROSET.";
    };
    lvmConfig = lib.mkOption {
      type = lib.types.lines;
      default = "";
      description = "Extra lvm.conf lines (the dry run adds read_only_volume_list).";
    };
    hostKeyTypes = lib.mkOption {
      type = lib.types.listOf (
        lib.types.enum [
          "ed25519"
          "ecdsa"
          "rsa"
        ]
      );
      default = [ "ed25519" ];
      description = "sshd host keys at /etc/ssh/ssh_host_<type>_key; generated at boot when missing.";
    };
    units = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      default = units;
      description = "The dead-man and thermal-guard scripts (<name>-deadman, <name>-thermal-guard).";
    };
    cmdline = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      # Exactly what the netboot module's kexec-boot script passes.
      default = "init=${config.system.build.toplevel}/init ${toString config.boot.kernelParams}";
      description = "The kernel command line the launcher passes to kexec.";
    };
  };

  config = {
    nasKexec.facts = lib.mapAttrs (_: lib.mkDefault) baseFacts;

    system.stateVersion = "26.11";
    networking.hostName = lib.mkDefault facts.hostName;
    time.timeZone = "Europe/Berlin";

    # --- kernel ------------------------------------------------------------------------------
    # The LTS kernel hardware.nix uses for the real install (duplicated on purpose: the real
    # host modules are not imported here). Keep the series in step with hardware.nix's pin.
    boot.kernelPackages = pkgs.linuxPackages_6_18;
    # frankcrawford it87 (IT8613E fans): loaded by hand by a procedure step only, never
    # automatically. It installs to the same path as the in-tree it87, so move it to
    # updates/, which depmod always prefers.
    boot.extraModulePackages = [
      (
        let
          kv = config.boot.kernelPackages.kernel.modDirVersion;
        in
        pkgs.runCommand "it87-frankcrawford-updates-${kv}" { } ''
          mkdir -p $out/lib/modules/${kv}/updates
          ln -s ${config.boot.kernelPackages.it87}/lib/modules/${kv}/kernel/drivers/hwmon/it87.ko \
            $out/lib/modules/${kv}/updates/it87.ko
        ''
      )
    ];
    boot.initrd.kernelModules = [ cfg.watchdogModule ];
    boot.kernelModules = [
      cfg.watchdogModule
      "drivetemp" # HDD temperatures for the thermal guard
      "coretemp"
    ];
    # The IT87 must be /dev/watchdog0 (on UGOS iTCO is watchdog1 and inactive). Blacklisting
    # only stops alias-based autoloading: it87 carries DMI aliases for other boards, and an
    # explicit `modprobe it87` still works.
    boot.blacklistedKernelModules = [
      "iTCO_wdt"
      "iTCO_vendor_support"
      "it87"
    ];
    # No disk drivers in the initrd: disks first appear in stage 2, where udev marks them
    # read-only. The initrd only needs squashfs/loop/overlay (netboot.nix) and the watchdog.
    boot.initrd.includeDefaultModules = false;
    boot.kernelParams = [
      "panic=30" # a kernel panic reboots after 30 s
      "systemd.crash_reboot=1" # so does a crashed PID 1
      # UGOS's it87_wdt stops the timer at the kexec (watchdog_stop_on_reboot), so nothing
      # watches the jump. PID 1 arms it again already in the initrd (where the module loads),
      # and keeps it armed in stage 2.
      "systemd.watchdog_device=/dev/watchdog0"
      "systemd.watchdog_sec=10min"
      "watchdog.open_timeout=600" # should a WDT ever be found running: 10 min of kernel pings, no more
      "systemd.gpt_auto=0" # never auto-mount or swap on partitions found on the disks
      "rd.systemd.gpt_auto=0"
      "noresume" # never resume from a hibernation image found on a disk
    ];
    # PID 1 retries opening a missing watchdog at most every 5 s, and the initrd is usually
    # over sooner: it gets until PID 1 has armed the watchdog (20 s at most), and the
    # systemctl calls keep PID 1's loop, which does the retry, turning.
    boot.initrd.systemd.services."${cfg.name}-watchdog-armed" = {
      description = "Wait until PID 1 has armed the hardware watchdog";
      wantedBy = [ "initrd.target" ];
      before = [ "initrd.target" ];
      after = [ "systemd-modules-load.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        for _ in $(seq 40); do
          if [ "$(cat /sys/class/watchdog/watchdog0/state 2>/dev/null)" = active ]; then
            echo "hardware watchdog armed by PID 1 in the initrd"
            exit 0
          fi
          systemctl show -p Version >/dev/null 2>&1 || true
          sleep 0.5
        done
        echo "hardware watchdog still not armed after 20 s; stage 2 tries again"
      '';
    };
    # A boot that hangs on a job (PID 1 alive and pinging the watchdog) reboots too.
    boot.initrd.systemd.targets.initrd.unitConfig = {
      JobTimeoutSec = "15min";
      JobTimeoutAction = "reboot-force";
    };
    systemd.targets.multi-user.unitConfig = {
      JobTimeoutSec = "15min";
      JobTimeoutAction = "reboot-force";
    };
    hardware.firmware = [ i915Firmware ];

    # --- read-only disks -------------------------------------------------------------------------
    services.udev.packages = [ (roRules cfg.roRun) ];
    boot.initrd.services.udev.packages = [ (roRules plainRo) ];
    boot.initrd.services.udev.binPackages = [ pkgs.util-linux ];

    # --- nothing assembles, activates, mounts or trims on its own -------------------------------
    boot.swraid.enable = lib.mkForce false; # no md udev rules; mdadm stays available as a tool
    # Keep services.lvm for the device-mapper udev rules dmsetup needs, but never auto-activate.
    services.lvm.enable = true;
    boot.initrd.services.lvm.enable = false;
    environment.etc."lvm/lvm.conf".text = lib.mkAfter (
      ''
        global/event_activation = 0
        global/metadata_read_only = 1
        activation/auto_activation_volume_list = [ ]
        activation/monitoring = 0
        devices/global_filter = [ "a|^/dev/md[0-9]+$|", "r|.*|" ]
        devices/use_devicesfile = 0
        backup/backup = 0
        backup/archive = 0
      ''
      + cfg.lvmConfig
    );
    swapDevices = lib.mkForce [ ];
    services.fstrim.enable = false;
    boot.bcache.enable = false; # no bcache udev rules registering anything found on a disk
    # systemd-pstore deletes crash records from the EFI/firmware backend after reading them.
    systemd.services.systemd-pstore.enable = false;

    # --- network: static, so no DHCP client-id surprises -----------------------------------------
    networking.useDHCP = false;
    networking.useNetworkd = true;
    systemd.network = {
      enable = true;
      wait-online.enable = false;
      # Non-kernel names by permanent MAC (facts.nix: ethN would collide with the kernel's).
      links."10-lan0" = {
        matchConfig.PermanentMACAddress = facts.nic.mac;
        linkConfig.Name = "lan0";
      };
      links."10-lan1" = {
        matchConfig.PermanentMACAddress = facts.nic.mac2;
        linkConfig.Name = "lan1";
      };
      # Matched by MAC, so it still applies if a rename ever fails. lan1 stays unconfigured.
      networks."10-lan0" = {
        matchConfig.PermanentMACAddress = facts.nic.mac;
        address = [ facts.nic.address ];
        gateway = [ facts.nic.gateway ];
        dns = [ facts.nic.dns ];
        networkConfig = {
          IPv6AcceptRA = true;
          IPv6PrivacyExtensions = "no";
          LinkLocalAddressing = "ipv6";
        };
        ipv6AcceptRAConfig.Token = facts.nic.ipv6Token; # also a test of the token itself
      };
    };

    # --- sshd: root by key only -----------------------------------------------------------------
    # Host keys missing at boot are generated (the store is world-readable, so none is baked
    # in). IPv4 from the LAN only: the ::155 token can re-open UGOS's Fritz!Box IPv6 pinhole,
    # so port 22 must not answer on a global IPv6 address. sshd does not even listen on IPv6.
    services.openssh = {
      enable = true;
      openFirewall = false;
      listenAddresses = [
        {
          addr = "0.0.0.0";
          port = 22;
        }
      ];
      hostKeys = map (
        type:
        {
          inherit type;
          path = "/etc/ssh/ssh_host_${type}_key";
        }
        // lib.optionalAttrs (type == "rsa") { bits = 4096; }
        // lib.optionalAttrs (type == "ecdsa") { bits = 256; }
      ) cfg.hostKeyTypes;
      settings = {
        PermitRootLogin = "prohibit-password";
        PasswordAuthentication = false;
        KbdInteractiveAuthentication = false;
      };
    };
    networking.firewall.extraCommands = ''
      iptables -A nixos-fw -i ${facts.nic.name} -s ${facts.nic.lan} -p tcp --dport 22 -j nixos-fw-accept
    '';
    # A short press of the power button reboots (logind's default would power off, and the
    # box then stays off until someone presses it again). Only if the kernel offers a
    # "Power Button" input: UGOS reads the button through its own ug_gpio_btn.
    services.logind.settings.Login.HandlePowerKey = "reboot";
    users.mutableUsers = false;
    users.users.root = {
      hashedPassword = "!";
      openssh.authorizedKeys.keys = [
        ''cert-authority,principals="jonaa" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOYo5DYEVEzpcBwde4pKzslSLl0PQK4HCkPi9CEXdIwg ABDINGHOFF SSH CA''
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOKkOZNideZQpc+HVcPt/UcAyOMYAuMNuCK5JZ/kxm8w jonaa@surface"
      ];
    };

    # --- watchdog, dead-man switches, thermal guard ----------------------------------------------
    systemd.settings.Manager = {
      WatchdogDevice = "/dev/watchdog0";
      RuntimeWatchdogSec = "10min"; # a hung image resets the box
      RebootWatchdogSec = "10min";
    };

    systemd.generators."${cfg.name}-deadman" = "${units}/bin/${cfg.name}-deadman-generator";
    systemd.timers."${cfg.name}-deadman-alive" = {
      description = "${cfg.title} dead-man: reboot unless /run/${cfg.name}-alive exists";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = cfg.aliveTimeout;
        AccuracySec = "1s";
      };
    };
    systemd.services."${cfg.name}-deadman-alive" = {
      description = "${cfg.title} dead-man check: /run/${cfg.name}-alive";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${units}/bin/${cfg.name}-deadman alive";
      };
    };
    systemd.timers."${cfg.name}-deadman-cap" = {
      description = "${cfg.title} hard cap: reboot unless /run/${cfg.name}-extend exists";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = cfg.maxRuntime;
        OnUnitActiveSec = cfg.capRecheck;
        AccuracySec = "1s";
      };
    };
    systemd.services."${cfg.name}-deadman-cap" = {
      description = "${cfg.title} hard cap check: /run/${cfg.name}-extend";
      environment = {
        DR_CAP_GRACE = toString cfg.capGrace;
        DR_EXTEND_VALID = toString cfg.extendValid;
      };
      serviceConfig = {
        Type = "oneshot";
        TimeoutStartSec = "infinity";
        ExecStart = "${units}/bin/${cfg.name}-deadman cap";
      };
    };
    # Every touch of /run/<name>-extend lands in the journal, with the time it holds until.
    systemd.paths."${cfg.name}-deadman-extend" = {
      description = "${cfg.title}: log renewals of /run/${cfg.name}-extend";
      wantedBy = [ "paths.target" ];
      pathConfig.PathChanged = "/run/${cfg.name}-extend";
    };
    systemd.services."${cfg.name}-deadman-extend" = {
      description = "${cfg.title}: log a renewal of /run/${cfg.name}-extend";
      environment.DR_EXTEND_VALID = toString cfg.extendValid;
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${units}/bin/${cfg.name}-deadman extend";
      };
    };
    systemd.services."${cfg.name}-thermal-guard" = {
      description = "${cfg.title} thermal guard: reboot if disks or CPU overheat";
      wantedBy = [ "multi-user.target" ];
      after = [ "systemd-modules-load.service" ];
      unitConfig.StartLimitIntervalSec = 0;
      serviceConfig = {
        ExecStartPre = "${pkgs.coreutils}/bin/mkdir -p /run/${cfg.name}";
        ExecStart = "${units}/bin/${cfg.name}-thermal-guard";
        Restart = "always";
        RestartSec = 5;
      };
    };

    environment.etc."${cfg.name}/facts.env".source = factsFile;
  };
}
