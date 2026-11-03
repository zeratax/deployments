# UGREEN DXP8800 Plus: boot, kernel, firmware, iGPU, watchdog. Measured facts: ./README.md.
{ pkgs, ... }:
{
  imports = [
    ./fans.nix # IT8613E fan control (Phase-2 gate; switch off with nas.fans.enable = false)
  ];

  boot.loader.systemd-boot = {
    enable = true;
    # Not 20: a distinct kernel+initrd pair is ~55 MiB (measured), 20 of them would not fit the
    # 1 GiB ESP, and a full ESP makes `switch`/deploy fail at the bootloader step. 15 leaves room
    # for the extra generation during an install and for the initrd growing. Until
    # `nas-cutover-first-boot --finalize`, the cutover's rescue installer (~660 MiB) shares the ESP:
    # room for about five distinct pairs; the helper warns below 150 MiB free.
    configurationLimit = 15;
    # Headless box: otherwise `init=/bin/sh` can be appended at the boot menu (root, no password).
    editor = false;
  };
  boot.loader.efi.canTouchEfiVariables = true;

  # THE kernel choice, pinned to the 6.18 LTS series (UGOS runs 6.18 too) rather than the
  # floating `pkgs.linuxPackages`, so a `nix flake update` can never move the kernel series
  # under the pools; bump it here by hand. Everything kernel-specific (the it87 module in
  # fans.nix, the dry-run image) follows this one line via config.boot.kernelPackages.
  boot.kernelPackages = pkgs.linuxPackages_6_18;

  # nvme: root. ahci/sd_mod: the SATA HDDs (md assembly is storage.nix's job). xhci/usb_storage:
  # the USB backup drive and a rescue keyboard/stick.
  boot.initrd.availableKernelModules = [
    "nvme"
    "ahci"
    "xhci_pci"
    "usb_storage"
    "sd_mod"
  ];

  hardware.enableRedistributableFirmware = true;
  hardware.cpu.intel.updateMicrocode = true;

  # Temperatures: coretemp = CPU package, drivetemp = SATA disks (hwmon, no smartctl needed).
  # it87_wdt = the IT8613E watchdog, see below.
  boot.kernelModules = [
    "coretemp"
    "drivetemp"
    "it87_wdt"
  ];

  # ── Watchdog ────────────────────────────────────────────────────────────────────────────────
  # Same policy as UGOS: systemd pings the hardware watchdog while running (a hung box resets
  # after 20 min) and arms a 2 min limit once shutdown starts (a hung shutdown can't block the
  # box forever). Mainline it87_wdt supports the IT8613E (chip id 0x8613).
  #
  # - it87_wdt is not autoloaded, so it goes into the initrd too: the device then exists before
  #   PID 1 of the real system opens it.
  # - iTCO_wdt (the PCH watchdog) is blacklisted: otherwise module load order can make iTCO
  #   "watchdog0" and systemd would ping the wrong device (UGOS: IT87 = watchdog0, iTCO = 1).
  # - The driver also adopts a watchdog the firmware left running and the core pings it until
  #   userspace opens it (commit 88b2ab346436, backported to 6.18 between 6.18.15 and 6.18.20,
  #   so the pinned 6.18.x has it).
  boot.initrd.kernelModules = [ "it87_wdt" ];
  boot.blacklistedKernelModules = [ "iTCO_wdt" ];
  systemd.settings.Manager = {
    WatchdogDevice = "/dev/watchdog0";
    RuntimeWatchdogSec = "20min";
    RebootWatchdogSec = "2min";
  };

  # ── iGPU: Intel UHD (Alder Lake-UP3, 8086:4628) ─────────────────────────────────────────────
  # iHD = VAAPI for Jellyfin/Immich transcoding, vpl-gpu-rt = QSV (oneVPL) on 11th gen and
  # newer, compute-runtime = OpenCL/Level Zero (Immich ML via OpenVINO, Ollama). The containers
  # bring their own userland and only need /dev/dri; this is for the host tools
  # (vainfo, intel_gpu_top) and the later native services.
  hardware.graphics = {
    enable = true;
    extraPackages = with pkgs; [
      intel-media-driver
      vpl-gpu-rt
      intel-compute-runtime
    ];
  };
  environment.sessionVariables.LIBVA_DRIVER_NAME = "iHD";

  # ── TODO (later steps, deliberately not enabled yet) ────────────────────────────────────────
  # - LEDs: HT32F52231 MCU at i2c 0x3a (8 disk LEDs + power + network). Only needed for bay
  #   identification; community driver miskcoo/ugreen_leds_controller targets this exact MCU.
  # - BIOS: UGOS reports /proc/it86/startup = "power off", i.e. the board stays off after an AC
  #   loss. That is a BIOS setting (restore-on-AC-loss), not an OS one: check it before relying
  #   on the NAS coming back by itself after a power cut (see ups.nix).
}
