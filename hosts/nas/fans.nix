# Fan control for the UGREEN DXP8800 Plus (ITE IT8613E Super I/O).
#
# !!! UNVERIFIED ON HARDWARE !!!  The channel mapping comes from UGREEN's GPL source and
# community reports, the curves from UGOS's own /etc/default/dxp8800.conf. Nothing here has
# spun a real fan yet. The dry run (hosts/nas/dryrun) must read real RPMs (`sensors`,
# `journalctl -u nas-fans`) before this is trusted; switch it off with `nas.fans.enable = false`
# if it misbehaves (after a switch the fans sit at 255 until the next reboot, then the firmware
# is in charge again).
#
# Why a daemon of our own: pwmconfig/fancontrol cannot drive this chip ("manual control mode
# not supported"), and under UGOS the fans are owned by the vendor's /usr/sbin/hwmonitor.
#
#   driver   frankcrawford's out-of-tree `it87` (the in-tree one has no IT8613E). No mmio,
#            force_id or fix_pwm_polarity. The in-tree driver has the same module name, and
#            which file `modprobe it87` picks is depmod's decision, not a rule: in this build
#            modules.dep points at the out-of-tree one, but the DRY RUN must verify it with
#            `modinfo -n it87` (the fork has the mmio / fix_pwm_polarity parameters).
#   channels pwm2/fan2 = CPU fan; pwm3/fan3 + pwm4/fan4 = the two system (drive) fans, which
#            UGOS always drives with the same duty. There is no pwm1/fan1.
#   curves   hosts/nas/fans/fancurve.py (pure, unit-tested by fans-test.nix). CPU fan: CPU
#            package temperature. System fans: the largest of hottest HDD, CPU (from 65 degC)
#            and hottest NVMe composite temperature (from 60 degC; ours, the SN850X runs hot).
#            Safety net: hottest HDD >= 55 degC or CPU >= 90 degC puts ALL channels at 255, which
#            also covers a wrong channel map.
#   daemon   hosts/nas/fans/fanctl.py: 10 s loop, stdlib python, log-on-change
#
# Fail-safe: every error, missing sensor or exit ends in full speed (255) on all channels;
# systemd restarts the daemon, kills it if the loop hangs (WatchdogSec) and ExecStopPost forces
# full speed again. The duty never goes below 70/255, so no fan can stop.
#
# Alerts: going to fail-safe because a sensor or the driver failed (or finding no it87 device)
# is pushed through nas-notify (notify.nix), once per episode and at most once an hour, also
# across daemon restarts. Curve changes and the heat safety net are never pushed. The push runs
# in the background (nas-notify only hands it to systemd); it can neither block nor break the
# control loop.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.nas.fans;

  fanctl = pkgs.runCommand "nas-fanctl" { } ''
    install -Dm644 ${./fans/fancurve.py} $out/lib/nas-fanctl/fancurve.py
    install -Dm755 ${./fans/fanctl.py} $out/lib/nas-fanctl/fanctl.py
  '';
  python = lib.getExe pkgs.python3;
  script = "${fanctl}/lib/nas-fanctl/fanctl.py";
in
{
  imports = [ ./notify.nix ];

  options.nas.fans.enable = lib.mkOption {
    type = lib.types.bool;
    default = true;
    description = ''
      Load the it87 driver and run the fan control daemon. Unverified on hardware: turn this
      off at cutover if the dry run shows a problem.

      Turning it off with a `switch` stops the daemon, and its fail-safe leaves every fan at
      255 in manual mode; the already loaded driver is not unloaded, so they STAY there until
      the next reboot, when the firmware is in charge again.
    '';
  };

  config = lib.mkIf cfg.enable {
    boot.extraModulePackages = [ config.boot.kernelPackages.it87 ];
    boot.kernelModules = [ "it87" ];
    # No `ignore_resource_conflict=1`: the dry run on the real box (2026-11-02) loaded this
    # driver without options and read fan2/3/4 fine, and that option is the one the driver's
    # README warns can race ACPI into an unexpected reset. Add it back only if the chip stops
    # binding (no hwmon under /sys/devices/platform/it87.*).

    systemd.services.nas-fans = {
      description = "NAS fan control (it87 PWM, UGOS curves, fail-safe 255)";
      wantedBy = [ "multi-user.target" ];
      after = [ "systemd-modules-load.service" ];
      unitConfig.StartLimitIntervalSec = 0; # restart for ever, a stopped daemon means loud fans
      serviceConfig = {
        Type = "notify";
        NotifyAccess = "main";
        ExecStart = "${python} -I -u ${script}";
        # Also runs after a crash, a watchdog kill and on shutdown: leave the fans fast.
        ExecStopPost = "${python} -I ${script} --failsafe";
        Restart = "always";
        RestartSec = "5s";
        # Pinged every cycle (10 s) and between sensor reads; a hung drive read can take 50 s.
        WatchdogSec = "120s";
        TimeoutStopSec = "20s";

        # Fail-safe alerts (fanctl.py: Alerter). The stamp (time of the last push) lives in
        # /run, kept across restarts, so a restart loop cannot push every 5 s.
        Environment = [
          "NAS_NOTIFY=${config.nas.notify.command}"
          "NAS_FANS_ALERT_STAMP=/run/nas-fans/last-alert"
        ];
        RuntimeDirectory = "nas-fans";
        RuntimeDirectoryPreserve = "yes";

        # It only touches sysfs (writable under ProtectSystem=strict) and /run/nas-fans.
        # No capabilities at all: the hwmon pwm/fan/temp attributes are root-owned 0644/0444 and
        # the daemon runs as root, so plain owner access suffices. VERIFY ON HARDWARE: if the
        # it87 writes fail with EACCES/EPERM, that driver wants a capability after all.
        CapabilityBoundingSet = "";
        NoNewPrivileges = true;
        PrivateTmp = true;
        PrivateDevices = true;
        ProtectHome = true;
        ProtectSystem = "strict";
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        RestrictNamespaces = true;
        # No network: AF_UNIX for sd_notify and for systemd-run, which nas-notify uses to hand an
        # alert to its own unit (notify.nix), and that unit does the HTTP. (tests/notify.nix)
        RestrictAddressFamilies = "AF_UNIX";
        IPAddressDeny = "any";
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        SystemCallFilter = [ "@system-service" ];
      };
    };
  };
}
