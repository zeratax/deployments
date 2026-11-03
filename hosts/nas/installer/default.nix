# nas-installer: the RAM-only image the phase-4 cutover runs in (vault "hosts/nas/NixOS
# migration.md" § Phase 4). Running UGOS kexecs into it (launch-installer-from-ugos.sh, which
# hands over the NAS's SSH host keys and smbpasswd in a cpio built in RAM), and the procedure
# (./procedure, ./RUNBOOK.md) assembles the arrays read-write, clears the UGACL bit on the real
# pools, prepares them with the NAS config's own lists and scripts, installs
# nixosConfigurations.nas on the system NVMe, and reboots into it. VM test: ./test.nix.
#
# It shares every safety layer of the dry-run image (../dryrun/kexec-image.nix: read-only disks
# by udev, nothing assembles on its own, watchdog from the initrd, dead-man, thermal guard,
# LAN-only sshd). What it adds:
#  - a write allowlist: a step makes a NAMED device writable, logging which and why: the md
#    member partitions (02) and the system NVMe (05, the rollback); rw_allow refuses anything
#    else, the udev rule leaves only listed devices writable, and the steps account writes per
#    partition (procedure/lib-installer.sh);
#  - the hold: whenever a reboot would not boot UGOS on pools as UGOS left them (from the first
#    UGACL clear on, 05, a fresh boot that finds a cleared pool or disko's partitions, the
#    rollback), the dead-man and the thermal guard no longer reboot; the thermal guard raises
#    the fans instead;
#  - records that last: root-only directories at the top of the pools (never /volume2/tmp,
#    which ages out), each record durable before the change it records;
#  - the rescue entry: from 05 on, this installer's kernel and initrd on the new ESP are the
#    preferred boot entry, so any reset after 05's first minute lands here, reachable over ssh;
#  - everything specific to the target comes from the target's own config (nasInstaller.target,
#    by default nixosConfigurations.nas of the same flake revision): its disko script, the
#    toplevel it may install, its normalization script and list, its tmpfiles rules, its Samba
#    guards, its sops file.
{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:
let
  cfg = config.nasInstaller;
  kx = config.nasKexec;
  facts = import ../dryrun/facts.nix;
  tc = cfg.target.config;

  ugreen-btrfs-progs =
    pkgs.ugreen-btrfs-progs or (pkgs.callPackage ../../../pkgs/ugreen-btrfs-progs.nix { });

  toolPackages = with pkgs; [
    # the procedure
    mdadm
    lvm2
    btrfs-progs
    ugreen-btrfs-progs
    util-linux
    e2fsprogs
    dosfstools
    gptfdisk
    parted
    efibootmgr
    age
    zstd
    pv
    restic
    sops
    ssh-to-age
    nixos-install-tools
    inputs.disko.packages.${pkgs.stdenv.hostPlatform.system}.disko or null
    attr
    acl
    jq
    gnutar
    findutils
    diffutils
    gawk
    gnused
    gnugrep
    procps
    psmisc
    kmod
    openssh
    # the dry run's diagnostics
    smartmontools
    nvme-cli
    dmidecode
    lm_sensors
    i2c-tools
    pciutils
    usbutils
    ethtool
    iproute2
    iputils
    curl
    tmux
    htop
    iotop
    sysstat
    file
    lsof
  ];

  rwAllow = "/run/installer/rw-allow";
  # The udev read-only rule's helper and the procedure's allowlist lookup (ro-helper.sh).
  roHelper = pkgs.runCommand "installer-ro-helper" { nativeBuildInputs = [ pkgs.makeWrapper ]; } ''
    install -Dm755 ${./procedure/ro-helper.sh} $out/libexec/ro-helper.sh
    patchShebangs --host $out/libexec
    makeWrapper $out/libexec/ro-helper.sh $out/bin/installer-ro-helper \
      --set PATH ${
        lib.makeBinPath [
          pkgs.coreutils
          pkgs.util-linux
        ]
      } \
      --set DR_RW_ALLOW ${rwAllow}
  '';

  # The procedure, with the dry run's lib.sh and lib-image.sh next to it; shellcheck at build.
  tools = pkgs.stdenvNoCC.mkDerivation {
    pname = "nas-installer-tools";
    version = "1";
    src = lib.fileset.toSource {
      root = ../.;
      fileset = lib.fileset.unions [
        ./procedure
        ../dryrun/procedure/lib.sh
        ../dryrun/procedure/lib-image.sh
      ];
    };
    nativeBuildInputs = [
      pkgs.makeWrapper
      pkgs.shellcheck
    ];
    buildInputs = [ pkgs.bash ];
    dontConfigure = true;
    postUnpack = ''
      mkdir $sourceRoot/p
      cp $sourceRoot/installer/procedure/* $sourceRoot/dryrun/procedure/lib.sh $sourceRoot/dryrun/procedure/lib-image.sh $sourceRoot/p/
    '';
    dontBuild = true;
    doCheck = true;
    checkPhase = ''
      runHook preCheck
      shellcheck --external-sources p/*.sh
      runHook postCheck
    '';
    installPhase =
      let
        wrap = lib.escapeShellArgs [
          "--prefix"
          "PATH"
          ":"
          (lib.makeBinPath (lib.filter (p: p != null) toolPackages ++ [ config.systemd.package ]))
          "--suffix"
          "PATH"
          ":"
          "/run/current-system/sw/bin"
          "--set-default"
          "DR_FACTS"
          "/etc/installer/facts.env"
        ];
      in
      ''
        runHook preInstall
        lx=$out/libexec/nas-installer
        install -Dm644 -t $lx p/lib.sh p/lib-image.sh p/lib-installer.sh p/step-name.sh
        install -Dm755 -t $lx p/[0-9][0-9]-*.sh p/status.sh p/rollback-to-ugos.sh p/run.sh p/wait.sh
        patchShebangs --host $lx
        for f in $lx/[0-9][0-9]-*.sh; do
          makeWrapper $f $out/bin/installer-$(basename $f .sh) ${wrap}
        done
        makeWrapper $lx/status.sh $out/bin/installer-status ${wrap}
        makeWrapper $lx/rollback-to-ugos.sh $out/bin/installer-rollback-to-ugos ${wrap}
        makeWrapper $lx/run.sh $out/bin/installer-run ${wrap}
        makeWrapper $lx/wait.sh $out/bin/installer-wait ${wrap}
        runHook postInstall
      '';
  };

  normalize = tc.nas.storage.normalizeOwnership;
  records = tc.system.build.nasCutover.recordsDir;
  sopsSecret = tc.sops.secrets.${cfg.sopsKey} or null;

  installerFacts = {
    DR_RUN = "/run/installer";
    DR_RW_ALLOW = rwAllow;
    DR_RO_HELPER = "${roHelper}/bin/installer-ro-helper";
    DR_SECRETS = "/run/installer/secrets";
    # Root-only, outside /volume2/tmp (jonaa's, aged out after 10 days): storage.nix's
    # normalization writes its records there too.
    DR_RECORDS_DIR = records;
    DR_STATE_DIR = "${records}/cutover";
    DR_TREE_DIR = tc.nas.cutover.treeDir; # where the tree was copied to (and launched from)
    DR_TREE_KEEP = "${records}/installer"; # where 05 keeps it (rescue entry, a later rollback)
    DR_DOCKER_META_DIR = "/volume1/nixos-migration";
    DR_DOCKER_DATA_ROOT = tc.virtualisation.docker.daemon.settings.data-root;
    DR_JONAA_HOME = "/home/jonaa";
    # chmod u+rwX, with a record (OWNERSHIP.md "Not fixable by chown": node_modules, of-dl, 0200)
    DR_MODE_TREES = [ "/home/jonaa/projects" ];
    DR_NORMALIZE_SCRIPT =
      if tc.system.build.nasCutover.normalizeOwnership == null then
        ""
      else
        "${tc.system.build.nasCutover.normalizeOwnership}";
    DR_NORMALIZE_TREES = map (p: p.path) normalize.paths;
    DR_NORMALIZE_EXCLUDE = normalize.exclude;
    DR_ROOTS_RULES = "${tc.system.build.nasCutover.rootsRules}";
    # Paperless runs as root and chowns consume to 0:0 at every start: SMB writes through an ACL.
    DR_CONSUME_DIR = "/volume1/Paperless/consume";
    DR_SMB_GUARDS = "${tc.system.build.nasSmbGuards}";
    # The one system this image installs; a string only, so its closure is not in the image.
    DR_NAS_TOPLEVEL = builtins.unsafeDiscardStringContext tc.system.build.toplevel.outPath;
    DR_DISKO_SCRIPT = "${tc.system.build.diskoScript}";
    DR_DISKO_DEVICE = tc.disko.devices.disk.system.device;
    # disko's disk-deactivate, which the disko script runs on the device first: reviewed
    # 2026-11-03 (it walks only the given disk's lsblk tree; the zfs swap part matches zd* only).
    # A new disko changes these and 05 stops until someone reviews the new one and updates them.
    DR_DISKO_DEACTIVATE = lib.concatStringsSep " " [
      "disk-deactivate=1d2b83b52f52d47c1d5abc85fbe820d51f4ed14800a22372fff181373dead2d4"
      "disk-deactivate.jq=7e5d7ecb4acfeba3898387fcbbd4490b7355b6ffa32770fa88bf7744585aa958"
      "zfs-swap-deactivate.jq=e4e8a0aa3f5500256c06fbb63b6a74773cc0e16bb8bf5f3a3f8a736cc8f22ace"
    ];
    DR_SYSTEM_DISK_MODEL = facts.systemNvme.model;
    DR_SYSTEM_DISK_SERIAL = facts.systemNvme.serial;
    DR_SYSTEM_DISK_BYTES = toString facts.systemNvmeBytes;
    # UGREEN's 8 bytes at the end of every superblock copy: as UGOS left them, and after --ugacl 0.
    DR_UGACL_TAIL = facts.ugaclTail;
    DR_STOCK_TAIL = facts.stockTail;
    DR_HOSTKEYS_FILE = "${cfg.hostKeysFile}";
    DR_SOPS_RECIPIENT_FILE = "${cfg.sopsRecipientFile}";
    DR_SOPS_FILE = if sopsSecret == null then "" else "${sopsSecret.sopsFile}";
    DR_SOPS_KEY = cfg.sopsKey;
    DR_RESCUE_ENTRY = tc.nas.cutover.rescueEntry;
    # Only RAM snapshots here: of the USB disk (03) and of the system disk's partitions (01).
    DR_COW_POOL1 = "0";
    DR_COW_POOL2 = "0";
    DR_COW_MEMBER = "256M";
    DR_COW_TMPFS = "1536M";
  };

  launcher = pkgs.replaceVars ../dryrun/ugos/launch-from-ugos.sh {
    inherit (facts) productName;
    name = kx.name;
    title = kx.title;
    secrets = "1";
    nicMac = facts.nic.mac;
    kexecWatchdog = kx.kexecWatchdog;
    aliveDefault = kx.aliveTimeout;
    capDefault = kx.maxRuntime;
    md1Uuid = facts.md1.uuid;
    md1Devices = toString facts.md1.devices;
    md2Uuid = facts.md2.uuid;
    md2Devices = toString facts.md2.devices;
  };
  postCheck = pkgs.replaceVars ../dryrun/ugos/ugos-post-check.sh {
    inherit (facts) incompatUgacl;
  };
  disks = tc.disko.devices;
in
{
  imports = [ ../dryrun/kexec-image.nix ];

  options.nasInstaller = {
    target = lib.mkOption {
      type = lib.types.unspecified;
      default = inputs.self.nixosConfigurations.nas;
      defaultText = lib.literalExpression "inputs.self.nixosConfigurations.nas";
      description = "The NixOS configuration this image installs (and takes its disko script, lists and scripts from).";
    };
    hostKeysFile = lib.mkOption {
      type = lib.types.path;
      default = pkgs.writeText "nas-host-keys.expected" (lib.concatLines facts.hostKeys);
      defaultText = lib.literalExpression "facts.hostKeys";
      description = "The NAS's SSH host public keys, one \"type base64\" per line; the launcher and step 00 refuse others.";
    };
    sopsRecipientFile = lib.mkOption {
      type = lib.types.path;
      default = pkgs.writeText "nas-sops-recipient" facts.nasAgeRecipient;
      defaultText = lib.literalExpression "facts.nasAgeRecipient";
      description = "File with the age recipient the ed25519 host key must derive (.sops.yaml).";
    };
    sopsKey = lib.mkOption {
      type = lib.types.str;
      default = "jonaa-password-hash";
      description = "A secret of the target's sops file that 00 and 06 decrypt with the host key, as a test.";
    };
  };

  config = {
    nasKexec = {
      name = "installer";
      title = "installer";
      facts = lib.mapAttrs (_: lib.mkDefault) installerFacts;
      maxRuntime = "8h";
      holdDir = "/run/installer/hold.d";
      roRun = "${roHelper}/bin/installer-ro-helper udev $devnode";
      hostKeyTypes = [
        "ed25519"
        "ecdsa"
        "rsa"
      ];
    };
    networking.hostName = "nas-installer";

    assertions = [
      {
        assertion = lib.attrNames disks.disk == [ "system" ] && disks.disk.system.device == "/dev/disk/by-id/${facts.nvmeId facts.systemNvme}";
        message = "nas-installer: the target's disko config must describe the system NVMe (/dev/disk/by-id/${facts.nvmeId facts.systemNvme}) and nothing else";
      }
      {
        assertion = lib.all (t: (disks.${t} or { }) == { }) [
          "mdadm"
          "lvm_vg"
          "zpool"
          "nodev"
        ];
        message = "nas-installer: the target's disko config must not define md, LVM, ZFS or nodev devices";
      }
      {
        assertion = lib.hasInfix facts.nasAgeRecipient (builtins.readFile ../.sops.yaml);
        message = "nas-installer: the NAS's age recipient is not in hosts/nas/.sops.yaml";
      }
    ];
    warnings = lib.optional (
      normalize.paths == [ ]
    ) "nas-installer: the target's nas.storage.normalizeOwnership.paths is empty; step 04 refuses without --skip-normalize";

    # The NAS's accounts with their numeric ids, so that names resolve here as on the NAS (the
    # tmpfiles rules name jonaa/admin/ingo, nas-smb-guard compares owner names). Locked, no home.
    users.groups = {
      admin.gid = 10;
      ughomeusers.gid = 133;
      Family.gid = 1000;
    };
    users.users =
      lib.mapAttrs
        (
          _: u:
          u
          // {
            isNormalUser = true;
            createHome = false;
            home = "/var/empty";
            hashedPassword = "!";
            shell = pkgs.shadow;
          }
        )
        {
          jonaa = {
            uid = 1000;
            group = "admin";
            extraGroups = [
              "users"
              "ughomeusers"
              "Family"
            ];
          };
          ingo = {
            uid = 1001;
            group = "users";
            extraGroups = [
              "ughomeusers"
              "Family"
            ];
          };
          paperless = {
            uid = 1002;
            group = "users";
          };
          homeassistant = {
            uid = 1003;
            group = "admin";
            extraGroups = [ "users" ];
          };
        };

    # --- the NAS's identity, from the launcher's cpio --------------------------------------------
    # The kernel unpacked it into the initramfs, which switch-root discards: move it to /run
    # (moved into the real root at switch-root), root-only.
    boot.initrd.systemd.services.installer-secrets = {
      description = "Move the NAS's host keys and smbpasswd from the initramfs to /run/installer";
      wantedBy = [ "initrd.target" ];
      before = [ "initrd.target" ];
      unitConfig.ConditionPathExists = "/nas-cutover-secrets";
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        UMask = "0077";
      };
      script = ''
        mkdir -p /run/installer
        rm -rf /run/installer/secrets
        cp -a /nas-cutover-secrets /run/installer/secrets
        chmod 0700 /run/installer /run/installer/secrets
        rm -rf /nas-cutover-secrets
        echo "the NAS's identity is in /run/installer/secrets"
      '';
    };
    # ... and sshd uses the host keys, so known_hosts everywhere stays valid.
    systemd.services.installer-host-keys = {
      description = "Install the NAS's own SSH host keys (from the launcher)";
      wantedBy = [ "sshd.service" ];
      before = [
        "sshd.service"
        "sshd-keygen.service"
      ];
      unitConfig.ConditionPathExists = "/run/installer/secrets/etc/ssh/ssh_host_ed25519_key";
      serviceConfig.Type = "oneshot";
      script = ''
        install -d -m 0755 /etc/ssh
        for t in ed25519 ecdsa rsa; do
          k=/run/installer/secrets/etc/ssh/ssh_host_''${t}_key
          [ -s "$k" ] || continue
          install -m 0600 "$k" /etc/ssh/
          install -m 0644 "$k.pub" /etc/ssh/
        done
      '';
    };
    # On the console, for whoever is at the box: a rescue boot has fresh host keys, compare these
    # with what ssh shows before streaming anything decrypted into it.
    systemd.services.installer-host-key-fingerprints = {
      description = "Show this installer's SSH host key fingerprints on the console";
      wantedBy = [ "multi-user.target" ];
      after = [ "sshd.service" ];
      path = [ pkgs.openssh ];
      serviceConfig = {
        Type = "oneshot";
        StandardOutput = "journal+console";
      };
      script = ''
        echo "nas-installer SSH host keys (compare with what ssh shows):"
        for k in /etc/ssh/ssh_host_*_key.pub; do ssh-keygen -l -f "$k"; done
      '';
    };

    users.motd = ''

      NAS CUTOVER INSTALLER (RAM only). Disks are read-only unless a step put them on its allowlist.
        touch /run/installer-alive    within ${kx.aliveTimeout} of boot, or it reboots by itself
        touch /run/installer-extend   to run past ${kx.maxRuntime}; each touch counts for ${toString (kx.extendValid / 60)} min
        installer-status              where are we (allowlist, hold, steps, write counters)
        procedure                     installer-00-preflight, -01-image-system-disk stream (in the
                                      session); installer-run 02 ... 06 (detached: installer-wait 0N)
        way back                      installer-rollback-to-ugos (RUNBOOK: "Rollback")
        RUNBOOK                       /etc/installer/RUNBOOK.md
      Once the pools are cleared (03) or the system disk rewritten (05), the image is HELD: no
      dead-man or thermal reboot; the way back is the rollback.
    '';

    environment.systemPackages = lib.filter (p: p != null) toolPackages ++ [
      tools
      roHelper
      kx.units
    ];
    environment.etc."installer/RUNBOOK.md".source = ./RUNBOOK.md;
    # nixos-install copies the closure from this store: 5 GiB of the 32 GiB RAM.
    nix.settings.experimental-features = [
      "nix-command"
      "flakes"
    ];

    # bzImage + initrd + a static kexec and cpio + the launcher, ready to copy to the NAS.
    system.build.installerTree =
      pkgs.runCommand "nas-installer-kexec-tree" { nativeBuildInputs = [ pkgs.shellcheck ]; }
        ''
          mkdir $out
          ln -s ${config.system.build.kernel}/${config.system.boot.loader.kernelFile} $out/bzImage
          ln -s ${config.system.build.netbootRamdisk}/initrd $out/initrd
          ln -s ${pkgs.pkgsStatic.kexec-tools}/bin/kexec $out/kexec
          ln -s ${pkgs.pkgsStatic.cpio}/bin/cpio $out/cpio
          echo ${lib.escapeShellArg kx.cmdline} > $out/cmdline
          install -m755 ${launcher} $out/launch-installer-from-ugos.sh
          install -m755 ${postCheck} $out/ugos-post-check.sh
          install -m755 ${../dryrun/verify-image.sh} $out/verify-image.sh # for surface (01)
          install -m644 ${./RUNBOOK.md} $out/RUNBOOK.md
          install -m644 ${cfg.hostKeysFile} $out/hostkeys.expected
          shellcheck $out/launch-installer-from-ugos.sh $out/ugos-post-check.sh $out/verify-image.sh
          cd $out
          sha256sum bzImage initrd kexec cpio cmdline launch-installer-from-ugos.sh ugos-post-check.sh \
            verify-image.sh RUNBOOK.md hostkeys.expected > SHA256SUMS
        '';
  };
}
