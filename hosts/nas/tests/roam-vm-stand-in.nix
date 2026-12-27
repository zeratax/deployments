# A stand-in for a VM under the real units of ../roam/vm.nix, for the tests beside this file: a service that
# takes a moment to stop, and an sshd that says its version. `echo N >/run/hangs`: its next N starts hang.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (config) version;
in
{
  imports = [
    (import ../roam/vm.nix {
      bootSeconds = 8;
      retrySeconds = 40;
      name = "roam-test";
      net = 9;
      authorizedKeys = [ ];
      shares = _: [ ];
    })
  ];
  options.version = lib.mkOption { default = "one"; };
  options.microvm = {
    stateDir = lib.mkOption { default = "/var/lib/microvms"; };
    vms = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule {
          options.autostart = lib.mkOption { };
          options.config = lib.mkOption {
            type = lib.types.raw;
            apply = _: { config.system.build.toplevel = version; };
          };
        }
      );
    };
  };
  options.nas.notify = {
    onFailure = lib.mkOption { default = "none.service"; };
    command = lib.mkOption {
      default = "${pkgs.writeShellScript "notify" ''echo "$*" >>/run/pushes''}";
    };
  };
  config = {
    _module.args = {
      inputs = { };
      piRoamGithub = { };
    };
    users.groups.roam = { };
    environment.etc."vm-version".text = version;
    networking.interfaces.lo.ipv4.addresses = [
      {
        address = "10.77.9.2";
        prefixLength = 32;
      }
    ];
    # microvm.nix's templates, as far as the switch sees them. The shares' daemons serve one start of
    # the VM and end with it; only a restart of their unit brings new ones.
    systemd.services."microvm-virtiofsd@" = {
      partOf = [ "microvm@%i.service" ];
      restartIfChanged = false;
      serviceConfig = {
        ExecStartPre = "${pkgs.coreutils}/bin/touch /run/shares";
        ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
        ExecStop = "${pkgs.coreutils}/bin/sleep 3"; # they take 8 s to stop
      };
    };
    systemd.services."microvm@" = {
      requires = [ "microvm-virtiofsd@%i.service" ];
      after = [ "microvm-virtiofsd@%i.service" ];
      restartIfChanged = false;
      script = ''
        rm /run/shares || { echo "no shares: a VM dies here"; exit 1; }
        if [ "$(cat /run/hangs 2>/dev/null || echo 0)" -gt 0 ]; then # that many starts hang
          echo $(($(cat /run/hangs) - 1)) >/run/hangs
          echo "the console of a hung start"
          trap "" TERM
          while :; do sleep 1; done
        fi
        v=$(cat /etc/vm-version) # as a VM boots what `current` links to
        sleep 2
        exec ${lib.getExe pkgs.socat} TCP-LISTEN:22,bind=10.77.9.2,reuseaddr,fork "SYSTEM:echo $v; sleep 30"
      '';
      serviceConfig = {
        ExecStop = "${pkgs.coreutils}/bin/sleep 2"; # a VM's shutdown
        SuccessExitStatus = 143;
        RestartSec = 5;
      };
    };
    systemd.services."microvm@roam-test" = {
      overrideStrategy = "asDropin";
      serviceConfig.X-RestartIfChanged = [
        ""
        true
      ];
      restartTriggers = [ version ];
    };
    systemd.services."microvm-virtiofsd@roam-test" = {
      overrideStrategy = "asDropin";
      serviceConfig.X-RestartIfChanged = [
        ""
        true
      ];
    };
  };
}
