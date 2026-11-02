# nas-dryrun: a RAM-only NixOS that running UGOS kexecs into (./ugos/launch-from-ugos.sh).
# It proves the pools mount on a stock kernel once the UGACL bit is cleared, on dm-snapshot
# overlays only, checks the hardware, and leaves every physical disk byte-for-byte untouched.
# Any reboot returns to UGOS. Facts: ../README.md. Reasons: vault "hosts/nas/NixOS
# migration.md" § Phase 3. Operator flow: ./RUNBOOK.md. VM test: ./test.nix.
#
# The safety layers both kexec images share (read-only disks by udev, nothing assembles on
# its own, watchdog, dead-man, thermal guard, LAN-only sshd) are in ./kexec-image.nix. The dry
# run adds:
#  - md never touches a raw partition: every member gets a dm-snapshot in RAM first (md
#    rewrites its bitmap superblock at each start, even --readonly). md runs --readonly, the
#    LVs are activated read-only (read_only_volume_list below), btrfstune only ever runs on
#    dm-snapshots of the LVs, and the USB backup disk is only mounted through a snapshot. All
#    COW files live in one size-capped tmpfs.
#  - Proof: per-disk write counters stay 0; md metadata (raw, O_DIRECT), PV areas and origin
#    regions are compared before/after (step 09); the VM test hashes the raw disk images.
#  - Nothing holds the dead-man or the thermal guard: any reboot returns to an untouched UGOS.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.nasKexec;
  facts = import ./facts.nix;

  # The local overlay (pkgs/overlay.nix) provides this; a plain nixosSystem builds it directly.
  ugreen-btrfs-progs =
    pkgs.ugreen-btrfs-progs or (pkgs.callPackage ../../../pkgs/ugreen-btrfs-progs.nix { });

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

  # The procedure and its wrappers; shellcheck runs at build time.
  tools = pkgs.stdenvNoCC.mkDerivation {
    pname = "nas-dryrun-tools";
    version = "1";
    src = lib.fileset.toSource {
      root = ./.;
      fileset = ./procedure;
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
      shellcheck --external-sources procedure/*.sh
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
        install -Dm644 -t $lx procedure/lib.sh procedure/lib-image.sh
        install -Dm755 -t $lx procedure/[0-9][0-9]*.sh procedure/status.sh
        patchShebangs --host $lx
        for f in $lx/[0-9][0-9]*.sh; do
          makeWrapper $f $out/bin/dryrun-$(basename $f .sh) ${wrap}
        done
        makeWrapper $lx/status.sh $out/bin/dryrun-status ${wrap}
        runHook postInstall
      '';
  };

  # What only the dry run needs on top of the shared facts (./kexec-image.nix).
  dryrunFacts = {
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
    DR_SHARE_PREDICTED = "d---------";
    DR_SHARE_OWNER = "1000:10"; # jonaa:admin
    DR_SHARE_MODE = "0770";
    DR_POOL1_CHECK_TIMEBOX = "2h";
    DR_POOL1_CHECK_MEMMAX = "6G";
    DR_POOL2_CHECK_TIMEBOX = "1h";
    DR_POOL2_CHECK_MEMMAX = "8G";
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
  };

  launcher = pkgs.replaceVars ./ugos/launch-from-ugos.sh {
    inherit (facts) productName;
    name = cfg.name;
    title = cfg.title;
    secrets = "0"; # nothing of UGOS's goes into the dry-run image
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
in
{
  imports = [ ./kexec-image.nix ];

  config = {
    nasKexec = {
      name = "dryrun";
      title = "dry run";
      facts = lib.mapAttrs (_: lib.mkDefault) dryrunFacts;
      lvmConfig = ''
        activation/read_only_volume_list = [ "${facts.pool1.vg}", "${facts.pool2.vg}" ]
      '';
    };
    networking.hostName = facts.hostName;

    users.motd = ''

      NAS DRY RUN (RAM only, all disks read-only). Any reboot returns to UGOS.
        touch /run/dryrun-alive    within ${cfg.aliveTimeout} of boot, or it reboots by itself
        touch /run/dryrun-extend   to run past ${cfg.maxRuntime}; each touch counts for ${
          toString (cfg.extendValid / 60)
        } min
        dryrun-status              where are we; procedure: dryrun-00-preflight ... dryrun-09-teardown
        RUNBOOK                    /etc/dryrun/RUNBOOK.md
    '';

    # --- tools -----------------------------------------------------------------------------------
    environment.systemPackages = toolPackages ++ [
      tools
      cfg.units
    ];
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
          echo ${lib.escapeShellArg cfg.cmdline} > $out/cmdline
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
