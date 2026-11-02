# nas-dryrun: a RAM-only NixOS that running UGOS kexecs into (./ugos/launch-from-ugos.sh).
# It proves the pools mount on a stock kernel once the UGACL bit is cleared, on dm-snapshot
# overlays only, checks the hardware, and leaves every physical disk byte-for-byte untouched.
# Any reboot returns to UGOS. Facts: ../README.md. Reasons: vault "hosts/nas/NixOS
# migration.md" § Phase 3. Operator flow: ./RUNBOOK.md. VM test: ./test.nix.
#
# Safety layers, outermost first:
#  1. udev sets every sd*/nvme* disk and partition read-only (BLKROSET) the moment it appears,
#     in the initrd and in stage 2; the kernel then refuses user-space writes (EPERM). The
#     flag does NOT stop writes issued by md/dm (the block layer only warns), hence layer 3.
#  2. Nothing assembles or activates on its own: no swraid (no md udev rules), LVM event
#     activation off, empty auto_activation_volume_list, metadata_read_only, and a device
#     filter that only lets LVM see md devices. No fileSystems, no swap, no fstrim.
#  3. md never touches a raw partition: every member gets a dm-snapshot in RAM first (md
#     rewrites its bitmap superblock at each start, even --readonly). md runs --readonly, the
#     LVs are activated read-only, btrfstune only ever runs on dm-snapshots of the LVs, and
#     the USB backup disk is only mounted through a snapshot. All COW files live in one
#     size-capped tmpfs.
#  4. Proof: per-disk write counters stay 0; md metadata (raw, O_DIRECT), PV areas and origin
#     regions are compared before/after (step 09); the VM test hashes the raw disk images.
#  5. Escape hatches: hardware watchdog (armed again from the initrd: UGOS's it87_wdt stops it
#     at the kexec, so the jump itself and early boot are not covered), job timeouts on the
#     boot targets, dead-man timers, thermal guard (heat and lost sensors), panic=30, and the
#     power button (a short press reboots into UGOS, if NixOS sees the button at all: step 06
#     checks). Anything that powers the box off, or a hang before the initrd arms the
#     watchdog, needs a human at the box (RUNBOOK).
{
  config,
  lib,
  pkgs,
  modulesPath,
  ...
}:
let
  cfg = config.nasDryrun;
  facts = import ./facts.nix;

  # The local overlay (pkgs/overlay.nix) provides this; a plain nixosSystem builds it directly.
  ugreen-btrfs-progs =
    pkgs.ugreen-btrfs-progs or (pkgs.callPackage ../../../pkgs/ugreen-btrfs-progs.nix { });

  # BLKROSET on every physical disk and partition as soon as udev sees it ("00-" sorts first, so
  # this RUN precedes any other). Only sd*/nvme* match: loop, ram, zram, dm and md are virtual
  # and stay as the procedure configures them.
  roRules = pkgs.writeTextFile {
    name = "dryrun-readonly-udev-rules";
    destination = "/lib/udev/rules.d/00-dryrun-readonly.rules";
    text = ''
      SUBSYSTEM=="block", ACTION=="add|change", KERNEL=="sd*|nvme*", RUN+="${lib.getExe' pkgs.util-linux "blockdev"} --setro $devnode"
    '';
  };

  # Only the iGPU's firmware (DMC/GuC/HuC); all of linux-firmware would bloat the RAM image.
  i915Firmware = pkgs.runCommand "i915-firmware" { } ''
    mkdir -p $out/lib/firmware
    cp -r ${pkgs.linux-firmware}/lib/firmware/i915 $out/lib/firmware/
  '';

  toolPackages = with pkgs; [
    mdadm
    lvm2
    btrfs-progs
    ugreen-btrfs-progs
    util-linux
    e2fsprogs
    dosfstools # fsck.vfat -n of the system disk's ESP (08)
    gptfdisk # sgdisk -v (08)
    age # 08 encrypts the system-disk image to Jona's key
    smartmontools
    nvme-cli
    hdparm
    dmidecode
    lm_sensors
    i2c-tools
    pciutils
    usbutils
    ethtool
    iproute2
    iputils
    curl
    jq
    zstd
    pv
    tmux
    htop
    iotop
    sysstat
    python3
    restic
    libva-utils
    intel-media-driver
    nut
    docker # dockerd + CLI; never started automatically (step 07 only)
    attr
    acl
    procps
    psmisc
    file
    lsof
    kmod
    openssh
  ];

  # The procedure, the unit scripts and their wrappers; shellcheck runs at build time.
  tools = pkgs.stdenvNoCC.mkDerivation {
    pname = "nas-dryrun-tools";
    version = "1";
    src = lib.fileset.toSource {
      root = ./.;
      fileset = lib.fileset.unions [
        ./procedure
        ./units
      ];
    };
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
      shellcheck --external-sources procedure/*.sh units/*.sh
      runHook postCheck
    '';
    installPhase =
      let
        wrap = lib.escapeShellArgs [
          "--prefix"
          "PATH"
          ":"
          (lib.makeBinPath (toolPackages ++ [ config.systemd.package ]))
          "--suffix"
          "PATH"
          ":"
          "/run/current-system/sw/bin"
          "--set-default"
          "DR_FACTS"
          "/etc/dryrun/facts.env"
          "--set"
          "LIBVA_DRIVERS_PATH"
          "${pkgs.intel-media-driver}/lib/dri"
        ];
      in
      ''
        runHook preInstall
        lx=$out/libexec/nas-dryrun
        install -Dm644 -t $lx procedure/lib.sh
        install -Dm755 -t $lx procedure/[0-9][0-9]*.sh procedure/status.sh units/*.sh
        patchShebangs --host $lx
        for f in $lx/[0-9][0-9]*.sh; do
          makeWrapper $f $out/bin/dryrun-$(basename $f .sh) ${wrap}
        done
        makeWrapper $lx/status.sh $out/bin/dryrun-status ${wrap}
        makeWrapper $lx/thermal-guard.sh $out/bin/dryrun-thermal-guard ${wrap}
        makeWrapper $lx/deadman.sh $out/bin/dryrun-deadman ${wrap}
        makeWrapper $lx/deadman-generator.sh $out/bin/dryrun-deadman-generator ${wrap}
        runHook postInstall
      '';
  };

  renderFact =
    k: v:
    if builtins.isList v then
      "${k}=(${lib.concatMapStringsSep " " lib.escapeShellArg v})"
    else
      "${k}=${lib.escapeShellArg v}";
  factsFile = pkgs.writeText "dryrun-facts.env" (
    lib.concatLines (lib.mapAttrsToList renderFact cfg.facts)
  );

  productionFacts = with facts; {
    DR_HOSTNAME = hostName;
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
    # RAM budget, 32 GiB (31 usable): the sparse COWs can grow to 8 + 8 GiB for the pools plus
    # 6 x 256 MiB (5 md members, the USB disk) = 17.5 GiB, and the tmpfs cap is exactly that
    # (lib.sh refuses a smaller one). Steps 04/05 write a few MiB; only 07 (docker) uses real
    # space, and stops dockerd at 70 % COW or < 2 GiB MemAvailable. The system needs ~1.5 GiB
    # (650 MiB squashfs in the initramfs); pool2's check is capped at 8 GiB (04, COWs still
    # empty), pool1's background lowmem check at 6 GiB.
    DR_COW_POOL1 = "8G";
    DR_COW_POOL2 = "8G";
    DR_COW_MEMBER = "256M"; # per md member and for the USB disk; md only writes its bitmap there
    DR_COW_TMPFS = "17920M";
    DR_COW_ABORT_PCT = "70";
    DR_MEM_ABORT_MIB = "2048";
    DR_USB_LABEL = usbLabel;
    DR_RESTIC_KEY = "docker/restic/backup.key"; # relative to pool2's top level (/volume2)
    DR_RESTIC_ENV = "docker/restic/restic.env";
    DR_RESTIC_SUBDIR = "restic";
    DR_RESTIC_PATHS = resticSamplePaths;
    DR_RESTIC_SAMPLES = "30";
    DR_SHARE_PREDICTED = "d---------";
    DR_SHARE_OWNER = "1000:10"; # jonaa:admin
    DR_SHARE_MODE = "0770";
    DR_JONAA = jonaa;
    DR_INGO = ingo;
    DR_WATCHDOG_IDENTITY = watchdogIdentity;
    DR_UPS_USB_ID = upsUsbId;
    DR_POOL1_CHECK_TIMEBOX = "2h";
    DR_POOL1_CHECK_MEMMAX = "6G";
    DR_POOL2_CHECK_TIMEBOX = "1h";
    DR_POOL2_CHECK_MEMMAX = "8G";
    DR_AGE_RECIPIENT = ageRecipient; # step 08's image holds UGOS's secrets
    DR_QGROUP_COW_MAX_PCT = "50"; # 05b: pool1's quota disable only with this much COW to spare
    # 05c inventory: "<pool>:<path>", small and critical trees first, Media last (it is huge).
    DR_INVENTORY_TREES = [
      "1:@home"
      "1:Paperless"
      "1:Projects"
      "1:Resources"
      "1:Games"
      "2:Unsorted"
      "2:docker"
      "1:Archive"
      "1:Media"
    ];
    DR_INVENTORY_TREE_TIMEBOX = "30m"; # coreutils timeout syntax
    DR_INVENTORY_TIMEBOX = "2h";
    DR_HOMES = [
      "@home/jonaa"
      "@home/ingo"
    ];
    DR_HOME_KEY_PATHS = [
      "projects"
      ".config"
      ".config/systemd/user"
      "documents"
      ".ssh"
    ];
    DR_DOCKER_DATA_ROOT = "/volume2/@docker";
    DR_DOCKER_MINUTES = "10";
    # dead-man defaults, for the cmdline-override generator
    DR_DEADMAN_ALIVE = cfg.aliveTimeout;
    DR_DEADMAN_CAP = cfg.maxRuntime;
    DR_DEADMAN_RECHECK = cfg.capRecheck;
    DR_DEADMAN_EXTEND_VALID = toString cfg.extendValid;
    # thermal guard
    DR_HWMON_ROOT = "/sys/class/hwmon";
    DR_THERMAL_STATE = "/run/dryrun/thermal.status";
    DR_THERMAL_SENSORS = "/run/dryrun/thermal.sensors"; # every sensor seen this boot
    DR_THERMAL_INTERVAL = "30";
    DR_THERMAL_SAMPLES = "2";
    DR_THERMAL_MISSING_SAMPLES = "10"; # a sensor gone for this many samples reboots too
    DR_THERMAL_LOG_EVERY = "10";
    DR_HDD_MAX = "50";
    DR_NVME_MAX = "80";
    DR_CPU_MAX = "95";
  };

  launcher = pkgs.replaceVars ./ugos/launch-from-ugos.sh {
    inherit (facts) productName;
    nicMac = facts.nic.mac;
    kexecWatchdog = cfg.kexecWatchdog;
    aliveDefault = cfg.aliveTimeout;
    capDefault = cfg.maxRuntime;
    md1Uuid = facts.md1.uuid;
    md1Devices = toString facts.md1.devices;
    md2Uuid = facts.md2.uuid;
    md2Devices = toString facts.md2.devices;
  };
  postCheck = pkgs.replaceVars ./ugos/ugos-post-check.sh {
    inherit (facts) incompatUgacl;
  };

  # Exactly what the netboot module's kexec-boot script passes.
  cmdline = "init=${config.system.build.toplevel}/init ${toString config.boot.kernelParams}";
in
{
  imports = [
    # The whole system lives in the initrd: tmpfs root + squashfs store, no disk needed.
    (modulesPath + "/installer/netboot/netboot.nix")
    (modulesPath + "/profiles/minimal.nix")
  ];

  options.nasDryrun = {
    facts = lib.mkOption {
      type = with lib.types; attrsOf (either str (listOf str));
      description = "Facts for the procedure scripts, rendered to /etc/dryrun/facts.env. Defaults are production (./facts.nix).";
    };
    aliveTimeout = lib.mkOption {
      type = lib.types.str;
      default = "20min";
      description = "Reboot this long after boot unless /run/dryrun-alive exists (kernel cmdline: dryrun.alive=).";
    };
    maxRuntime = lib.mkOption {
      type = lib.types.str;
      default = "4h";
      description = "Reboot this long after boot unless /run/dryrun-extend is fresh (dryrun.cap=).";
    };
    extendValid = lib.mkOption {
      type = lib.types.ints.positive;
      default = 7200;
      description = "Seconds a touch of /run/dryrun-extend holds the cap off; touch it again to renew.";
    };
    capRecheck = lib.mkOption {
      type = lib.types.str;
      default = "15min";
      description = "After the cap, re-check /run/dryrun-extend this often (dryrun.cap_recheck=).";
    };
    capGrace = lib.mkOption {
      type = lib.types.ints.positive;
      default = 60;
      description = "Seconds between the cap warning and the reboot (dryrun.cap_grace=).";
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
  };

  config = {
    nasDryrun.facts = lib.mapAttrs (_: lib.mkDefault) productionFacts;

    system.stateVersion = "26.11";
    networking.hostName = facts.hostName;
    time.timeZone = "Europe/Berlin";

    # --- kernel ------------------------------------------------------------------------------
    # The LTS kernel hardware.nix uses for the real install (duplicated on purpose: the real
    # host modules are not imported here). Keep the series in step with hardware.nix's pin.
    boot.kernelPackages = pkgs.linuxPackages_6_18;
    # frankcrawford it87 (IT8613E fans): loaded by hand in step 06 only, never automatically.
    # It installs to the same path as the in-tree it87, so move it to updates/, which depmod
    # always prefers.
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
    # only stops alias-based autoloading: it87 carries DMI aliases for other boards, and
    # step 06's explicit `modprobe it87` still works.
    boot.blacklistedKernelModules = [
      "iTCO_wdt"
      "iTCO_vendor_support"
      "it87"
    ];
    # No disk drivers in the initrd: disks first appear in stage 2, where udev marks them
    # read-only. The initrd only needs squashfs/loop/overlay (netboot.nix) and the watchdog.
    boot.initrd.includeDefaultModules = false;
    boot.kernelParams = [
      "panic=30" # a kernel panic reboots into UGOS after 30 s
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
    boot.initrd.systemd.services.dryrun-watchdog-armed = {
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
    # A boot that hangs on a job (PID 1 alive and pinging the watchdog) goes back to UGOS too.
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
    services.udev.packages = [ roRules ];
    boot.initrd.services.udev.packages = [ roRules ];
    boot.initrd.services.udev.binPackages = [ pkgs.util-linux ];

    # --- nothing assembles, activates, mounts or trims on its own -------------------------------
    boot.swraid.enable = lib.mkForce false; # no md udev rules; mdadm stays available as a tool
    # Keep services.lvm for the device-mapper udev rules dmsetup needs, but never auto-activate.
    services.lvm.enable = true;
    boot.initrd.services.lvm.enable = false;
    environment.etc."lvm/lvm.conf".text = lib.mkAfter ''
      global/event_activation = 0
      global/metadata_read_only = 1
      activation/auto_activation_volume_list = [ ]
      activation/read_only_volume_list = [ "${facts.pool1.vg}", "${facts.pool2.vg}" ]
      activation/monitoring = 0
      devices/global_filter = [ "a|^/dev/md[0-9]+$|", "r|.*|" ]
      devices/use_devicesfile = 0
      backup/backup = 0
      backup/archive = 0
    '';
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

    # --- sshd: root by key only; host keys are generated at boot (the store is world-readable) --
    # IPv4 from the LAN only: the ::155 token can re-open UGOS's Fritz!Box IPv6 pinhole, so
    # port 22 must not answer on a global IPv6 address. sshd does not even listen on IPv6.
    services.openssh = {
      enable = true;
      openFirewall = false;
      listenAddresses = [
        {
          addr = "0.0.0.0";
          port = 22;
        }
      ];
      hostKeys = [
        {
          type = "ed25519";
          path = "/etc/ssh/ssh_host_ed25519_key";
        }
      ];
      settings = {
        PermitRootLogin = "prohibit-password";
        PasswordAuthentication = false;
        KbdInteractiveAuthentication = false;
      };
    };
    networking.firewall.extraCommands = ''
      iptables -A nixos-fw -i ${facts.nic.name} -s ${facts.nic.lan} -p tcp --dport 22 -j nixos-fw-accept
    '';
    # A short press of the power button returns to UGOS (logind's default would power off,
    # and the box then stays off until someone presses it again). Only if the kernel offers a
    # "Power Button" input: UGOS reads the button through its own ug_gpio_btn; 06 checks.
    services.logind.settings.Login.HandlePowerKey = "reboot";
    users.mutableUsers = false;
    users.users.root = {
      hashedPassword = "!";
      openssh.authorizedKeys.keys = [
        ''cert-authority,principals="jonaa" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOYo5DYEVEzpcBwde4pKzslSLl0PQK4HCkPi9CEXdIwg ABDINGHOFF SSH CA''
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOKkOZNideZQpc+HVcPt/UcAyOMYAuMNuCK5JZ/kxm8w jonaa@surface"
      ];
    };
    users.motd = ''

      NAS DRY RUN (RAM only, all disks read-only). Any reboot returns to UGOS.
        touch /run/dryrun-alive    within ${cfg.aliveTimeout} of boot, or it reboots by itself
        touch /run/dryrun-extend   to run past ${cfg.maxRuntime}; each touch counts for ${
          toString (cfg.extendValid / 60)
        } min
        dryrun-status              where are we; procedure: dryrun-00-preflight ... dryrun-09-teardown
        RUNBOOK                    /etc/dryrun/RUNBOOK.md
    '';

    # --- watchdog, dead-man switches, thermal guard ----------------------------------------------
    systemd.settings.Manager = {
      WatchdogDevice = "/dev/watchdog0";
      RuntimeWatchdogSec = "10min"; # a hung image resets the box, and the firmware boots UGOS
      RebootWatchdogSec = "10min";
    };

    systemd.generators.dryrun-deadman = "${tools}/bin/dryrun-deadman-generator";
    systemd.timers.dryrun-deadman-alive = {
      description = "Dry run dead-man: reboot into UGOS unless /run/dryrun-alive exists";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = cfg.aliveTimeout;
        AccuracySec = "1s";
      };
    };
    systemd.services.dryrun-deadman-alive = {
      description = "Dry run dead-man check: /run/dryrun-alive";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${tools}/bin/dryrun-deadman alive";
      };
    };
    systemd.timers.dryrun-deadman-cap = {
      description = "Dry run hard cap: reboot into UGOS unless /run/dryrun-extend exists";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = cfg.maxRuntime;
        OnUnitActiveSec = cfg.capRecheck;
        AccuracySec = "1s";
      };
    };
    systemd.services.dryrun-deadman-cap = {
      description = "Dry run hard cap check: /run/dryrun-extend";
      environment = {
        DR_CAP_GRACE = toString cfg.capGrace;
        DR_EXTEND_VALID = toString cfg.extendValid;
      };
      serviceConfig = {
        Type = "oneshot";
        TimeoutStartSec = "infinity";
        ExecStart = "${tools}/bin/dryrun-deadman cap";
      };
    };
    # Every touch of /run/dryrun-extend lands in the journal, with the time it holds until.
    systemd.paths.dryrun-deadman-extend = {
      description = "Dry run: log renewals of /run/dryrun-extend";
      wantedBy = [ "paths.target" ];
      pathConfig.PathChanged = "/run/dryrun-extend";
    };
    systemd.services.dryrun-deadman-extend = {
      description = "Dry run: log a renewal of /run/dryrun-extend";
      environment.DR_EXTEND_VALID = toString cfg.extendValid;
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${tools}/bin/dryrun-deadman extend";
      };
    };
    systemd.services.dryrun-thermal-guard = {
      description = "Dry run thermal guard: reboot into UGOS if disks or CPU overheat";
      wantedBy = [ "multi-user.target" ];
      after = [ "systemd-modules-load.service" ];
      unitConfig.StartLimitIntervalSec = 0;
      serviceConfig = {
        ExecStartPre = "${pkgs.coreutils}/bin/mkdir -p /run/dryrun";
        ExecStart = "${tools}/bin/dryrun-thermal-guard";
        Restart = "always";
        RestartSec = 5;
      };
    };

    # --- tools -----------------------------------------------------------------------------------
    environment.systemPackages = toolPackages ++ [ tools ];
    environment.etc."dryrun/facts.env".source = factsFile;
    environment.etc."dryrun/RUNBOOK.md".source = ./RUNBOOK.md;
    environment.variables = {
      LIBVA_DRIVERS_PATH = "${pkgs.intel-media-driver}/lib/dri";
      LIBVA_DRIVER_NAME = "iHD";
      DOCKER_HOST = "unix:///run/dryrun/docker/docker.sock"; # step 07's dockerd, if running
    };

    # bzImage + initrd + a static kexec + the launcher, ready to copy to the NAS (RUNBOOK).
    system.build.dryrunTree =
      pkgs.runCommand "nas-dryrun-kexec-tree" { nativeBuildInputs = [ pkgs.shellcheck ]; }
        ''
          mkdir $out
          ln -s ${config.system.build.kernel}/${config.system.boot.loader.kernelFile} $out/bzImage
          ln -s ${config.system.build.netbootRamdisk}/initrd $out/initrd
          ln -s ${pkgs.pkgsStatic.kexec-tools}/bin/kexec $out/kexec
          echo ${lib.escapeShellArg cmdline} > $out/cmdline
          install -m755 ${launcher} $out/launch-from-ugos.sh
          install -m755 ${postCheck} $out/ugos-post-check.sh
          install -m755 ${./verify-image.sh} $out/verify-image.sh # for the receiving host (08)
          install -m644 ${./RUNBOOK.md} $out/RUNBOOK.md
          shellcheck $out/launch-from-ugos.sh $out/ugos-post-check.sh $out/verify-image.sh
          cd $out
          sha256sum bzImage initrd kexec cmdline launch-from-ugos.sh ugos-post-check.sh verify-image.sh \
            RUNBOOK.md > SHA256SUMS
        '';
  };
}
