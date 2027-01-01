# nas: Pi Roam's SSH host for kaine (the desktop with the RTX 3090), woken on connect.
#
# kaine sleeps when nobody uses it, and an SSH host in Roam can't wake anything. So Roam connects to
# 127.0.0.1:2290 instead, and every connection first wakes kaine: magic packets until its sshd
# answers, then the connection goes through to kaine:22. Per connection, not once: kaine may have
# gone back to sleep since the last one.
#
# In Roam: SSH host "kaine - GPU", Host 127.0.0.1, Port 2290, User pi, identity file
# ~/.ssh/kaine-roam (roam's). On kaine, the user `pi` takes that key only from the NAS's address,
# which is where this proxy connects from; its setup script is in the vault, not here.
#
# A wake from suspend takes ~15 s, from hibernate longer; a connect that gives up sooner fails once,
# and Roam's next try finds kaine awake.
{ lib, pkgs, ... }:
let
  kaine = "192.168.178.67";
  kaineMac = "00:d8:61:0f:29:6b";
  broadcast = "192.168.178.255"; # lan0's; magic packets don't cross routers
  port = 2290;
  wakeSeconds = 120;

  wakeAndProxy = pkgs.writeShellApplication {
    name = "roam-kaine-ssh";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.wakeonlan
      pkgs.socat
    ];
    # stdin/stdout are the connection: log to stderr only.
    text = ''
      up() { timeout 1 ${pkgs.bash}/bin/bash -c '</dev/tcp/${kaine}/22' 2>/dev/null; }
      if ! up; then
        echo "kaine asleep: waking it" >&2
        deadline=$(($(date +%s) + ${toString wakeSeconds}))
        until up; do
          if [ "$(date +%s)" -ge "$deadline" ]; then
            echo "kaine: no sshd after ${toString wakeSeconds} s" >&2
            exit 1
          fi
          wakeonlan -i ${broadcast} ${kaineMac} >/dev/null
          sleep 2
        done
        echo "kaine awake" >&2
      fi
      exec socat STDIO TCP:${kaine}:22
    '';
  };
in
{
  systemd.sockets.roam-kaine-ssh = {
    description = "SSH to kaine for Pi Roam (wakes it)";
    wantedBy = [ "sockets.target" ];
    listenStreams = [ "127.0.0.1:${toString port}" ];
    socketConfig = {
      Accept = true; # one service per connection, so each one wakes kaine if it sleeps
      MaxConnections = 8;
    };
  };
  systemd.services."roam-kaine-ssh@" = {
    description = "Wake kaine and proxy one SSH connection to it";
    serviceConfig = {
      ExecStart = lib.getExe wakeAndProxy;
      StandardInput = "socket";
      StandardOutput = "socket";
      StandardError = "journal";
      DynamicUser = true;
      PrivateTmp = true;
      ProtectHome = true;
      ProtectSystem = "strict";
      NoNewPrivileges = true;
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_UNIX"
      ];
      IPAddressDeny = "any";
      IPAddressAllow = [
        "localhost"
        kaine
        broadcast
      ];
    };
  };
}
