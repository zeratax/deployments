# nas: UPS (CyberPower CP900EPFCLCD, 540 W, on USB) through NUT. Port of the UGOS setup, with one
# deliberate behaviour change (below).
#
# BEHAVIOUR CHANGE vs UGOS: UGOS ran upsmon with MINSUPPLIES 0, so it never shut the NAS down,
# whatever the battery said. Here MINSUPPLIES is 1: when the battery gets low (15 %, see
# override.battery.charge.low) upsmon shuts the box down cleanly and, as the last step of the
# shutdown, tells the UPS to cut its outputs (ups-killpower, below). Whether the NAS then boots
# again by itself is a BIOS setting (restore on AC power loss; UGOS reports
# /proc/it86/startup = "power off", i.e. it would stay off). Jona to confirm both.
{ config, ... }:
let
  homeAssistant = "192.168.178.181";
in
{
  # Home Assistant (.181) logs in to upsd as user `nut` with this password. It is the one UGOS
  # used, kept so HA keeps working at cutover. Rotate it (this secret and HA's NUT integration)
  # once HA can be updated; until then the port below is only open to HA and to loopback.
  sops.secrets."nut-upsd-password" = {
    sopsFile = ./secrets/nas.yaml;
    restartUnits = [
      "upsd.service"
      "upsmon.service"
    ];
  };

  power.ups = {
    enable = true;
    mode = "netserver";
    # openFirewall stays off: the module would open 3493 to everything. See the rules below.

    ups.ups0 = {
      driver = "usbhid-ups";
      port = "auto";
      description = "CyberPower CP900EPFCLCD";
      directives = [
        # As on UGOS. ignorelb: the driver ignores the UPS's own low-battery flag and derives
        # LB from the thresholds instead; the charge threshold is overridden to 15 %.
        "ignorelb"
        "override.battery.charge.low = 15"
        # Kill-power timing: after the last shutdown step the UPS switches its outputs off
        # after offdelay (the NAS has that long to unmount, stop md/LVM and power off) and
        # back on after ondelay. CAUTION, from usbhid-ups(8): with offdelay > 0 many CyberPower
        # models restart the load after ondelay EVEN IF MAINS HAS NOT RETURNED. What keeps the
        # NAS from booting into a still-dead mains is the BIOS staying off after an AC loss;
        # do a real power-cut test before changing that BIOS setting.
        "offdelay = 120"
        "ondelay = 180"
      ];
    };

    # Both families. Reachability is the firewall's job (below), not the listen address's.
    upsd.listen = [
      { address = "0.0.0.0"; }
      { address = "::"; }
    ];

    # upsmon `primary` is all this account needs (upsd grants the monitoring actions with it);
    # kill-power goes through upsdrvctl, not through upsd, so no SET and no instant commands.
    # Home Assistant only reads.
    users.nut = {
      passwordFile = config.sops.secrets."nut-upsd-password".path;
      upsmon = "primary";
    };

    upsmon = {
      monitor.ups0 = {
        system = "ups0@localhost";
        user = "nut"; # password comes from users.nut above
        type = "primary";
      };
      # One supply (the UPS) feeds this box, and it must be alive: see the note at the top.
      settings.MINSUPPLIES = 1;
    };
  };

  # The module orders ups-killpower after shutdown.target only. Without this it can run while
  # the pools are still mounted, and the UPS countdown (offdelay) would then be racing the
  # unmounts. umount.target is reached once every mount unit is stopped.
  systemd.services.ups-killpower.after = [ "umount.target" ];

  # NUT (tcp/3493) is reachable from loopback and Home Assistant only. The docker bridges are
  # trusted interfaces, and NixOS accepts those at the very top of nixos-fw, ahead of
  # extraCommands, so a rule appended here could never refuse them. These are inserted at the
  # head of the chain instead, in front of every other accept. No extraStopCommands: the start
  # script flushes and rebuilds the nixos-fw chain on every start and reload.
  networking.firewall.extraCommands = ''
    iptables  -w -I nixos-fw 1 -i lo -p tcp --dport 3493 -j nixos-fw-accept
    iptables  -w -I nixos-fw 2 -s ${homeAssistant} -p tcp --dport 3493 -j nixos-fw-accept
    iptables  -w -I nixos-fw 3 -p tcp --dport 3493 -j DROP
    ip6tables -w -I nixos-fw 1 -i lo -p tcp --dport 3493 -j nixos-fw-accept
    ip6tables -w -I nixos-fw 2 -p tcp --dport 3493 -j DROP
  '';
}
