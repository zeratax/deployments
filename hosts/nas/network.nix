# nas: network. systemd-networkd + resolved, firewall, mDNS. Facts: ./README.md § Network.
{ ... }:
let
  # Both ports are AQC113 10G (atlantic). lan0 is the cabled one and the NAS's identity on the
  # LAN: the Fritz!Box reservation for .161 and its IPv6 pinhole (interface-ID ::155) hang off
  # this port's MAC.
  lan0Mac = "6c:1f:f7:a8:7e:40"; # PCI 0000:58:00.0
  lan1Mac = "6c:1f:f7:a8:7e:41"; # PCI 0000:57:00.0, only used if the cable is moved
in
{
  networking.useNetworkd = true;
  networking.useDHCP = false; # the networkd units below are the only configuration
  # No IPv6 temporary addresses anywhere (also the sysctl default for interfaces that appear
  # later). The step-A ddns containers publish the IPv6 address of the interface holding the
  # default route as AAAA; the pinhole and the DNS name need that to be the one stable ::155
  # address, with no privacy address next to it.
  networking.tempAddresses = "disabled";

  # ── Names ───────────────────────────────────────────────────────────────────────────────────
  # lan0/lan1, not eth0/eth1, on purpose. The kernel hands out ethN in probe order and probes
  # 57:00.0 first, so on this box eth0 is the OTHER port, and udev cannot swap two names the
  # kernel namespace still holds: a plain eth0/eth1 pair fails both renames ("File exists") and
  # leaves the cabled port misnamed (reproduced in a VM with two NICs in this order). Names the
  # kernel never uses cannot collide. Nothing on the box needs the name eth0.
  # WakeOnLan=magic: a magic packet wakes the box, e.g. after a UPS shutdown (the BIOS has to
  # allow it as well).
  systemd.network.links = {
    "10-lan0" = {
      matchConfig.PermanentMACAddress = lan0Mac;
      linkConfig = {
        Name = "lan0";
        WakeOnLan = "magic";
      };
    };
    "10-lan1" = {
      matchConfig.PermanentMACAddress = lan1Mac;
      linkConfig = {
        Name = "lan1";
        WakeOnLan = "magic";
      };
    };
  };

  # ── Addresses ───────────────────────────────────────────────────────────────────────────────
  # The .network units match by MAC, not by name, so a port that somehow misses its .link still
  # gets its address.
  #
  # lan0: static IPv4. No DHCP client id to match against the Fritz!Box (UGOS's dhclient sent a
  # hand-built one); Jona reserves .161 for this MAC there, so both sides agree. IPv6 stays
  # SLAAC from the router advertisements.
  systemd.network.networks."10-lan0" = {
    matchConfig = {
      MACAddress = lan0Mac;
      Type = "ether";
    };
    address = [ "192.168.178.161/24" ];
    gateway = [ "192.168.178.1" ];
    dns = [ "192.168.178.1" ];
    networkConfig = {
      DHCP = "no";
      # Explicit: the default is "off while IPv6 forwarding is on", and docker may turn that on.
      IPv6AcceptRA = true;
      # Exactly one global address per advertised prefix: the token one, no temporary ones
      # (see networking.tempAddresses above for why).
      IPv6PrivacyExtensions = "no";
    };
    # The Fritz!Box IPv6 pinhole and the AAAA records expect interface-ID ::155, so SLAAC must
    # build <prefix>::155. This replaces the (lapsed) UGOS `ip token set ::155 dev eth0` hook.
    # The ULA prefix the Fritz!Box also announces gets ::155 too, as it did under UGOS.
    ipv6AcceptRAConfig.Token = "static:::155";
    # lan0 is the port network-online.target waits for (RequiredForOnline defaults to yes).
  };

  # lan1: fallback. A cable moved to the other port still yields a reachable box (a DHCP lease).
  # It never counts for network-online, and gets no token: ::155 belongs to lan0.
  # The step-A ddns containers take the interface of the FIRST default route as the one whose
  # address they publish, so lan1's default routes (IPv4 from DHCP, IPv6 from RAs) carry a metric
  # far above lan0's (static gateway: the kernel default; RA routes: networkd's 1024) and can
  # never sort ahead of it while lan0 is up. Plain high metrics instead of "no default route
  # unless lan0 is down": that would need a script to react to carrier changes, this needs none,
  # and with lan0 down lan1's route is simply the only one.
  systemd.network.networks."20-lan1" = {
    matchConfig = {
      MACAddress = lan1Mac;
      Type = "ether";
    };
    networkConfig = {
      DHCP = "ipv4";
      IPv6AcceptRA = true;
      IPv6PrivacyExtensions = "no";
    };
    dhcpV4Config = {
      ClientIdentifier = "mac";
      RouteMetric = 4096; # networkd's default is 1024
      UseHostname = false;
    };
    ipv6AcceptRAConfig.RouteMetric = 4096;
    linkConfig.RequiredForOnline = "no";
  };

  # DNS comes from lan0's static config and the RAs (the Fritz!Box). resolved because docker
  # detects its stub (127.0.0.53) and hands containers the real upstream list instead.
  services.resolved = {
    enable = true;
    # avahi answers mDNS on :5353; two responders for nas.local fight over the name.
    settings.Resolve.MulticastDNS = "no";
  };

  # ── Firewall ────────────────────────────────────────────────────────────────────────────────
  # LAN-only services as plain ports: the Fritz!Box forwards nothing but 80/443 (traefik, which
  # docker publishes itself, past INPUT). Opened elsewhere: 22 ssh (ssh.nix), 5353/udp mDNS
  # (avahi below), SMB (samba.nix). 3493 (NUT) is deliberately NOT open: ups.nix lets only
  # loopback and Home Assistant in.
  networking.firewall = {
    enable = true;
    allowedTCPPorts = [
      7788 # media-encoder (http://nas.local:7788)
      8234 # archive-browser backend (system service)
      8235 # archive-browser DEV backend (user unit, started by hand)
      5173 # archive-browser UI (caddy)
      5174 # archive-browser DEV frontend (vite, user unit, started by hand)
      8244 # home-briefing backend
      5183 # home-briefing frontend
      8790 # a2f-review
      8082 # zellij web (traefik :8083 forwards here)
    ];
    # Containers reach services on the host through the bridges (traefik -> zellij web, ...).
    # `+` is iptables' wildcard (the default backend here); an nftables backend needs `br-*`.
    trustedInterfaces = [
      "docker0"
      "br-+"
    ];
  };

  # ── mDNS: nas.local ─────────────────────────────────────────────────────────────────────────
  services.avahi = {
    enable = true;
    nssmdns4 = true;
    openFirewall = true; # udp/5353
    settings = {
      # Only the cabled LAN port: otherwise ~15 docker bridges and 30 veths each get their own
      # records, and mDNS probes leaking between them can rename the host to nas-2.local. (On
      # the fallback port the box is found under its DHCP name instead.)
      server.allow-interfaces = [ "lan0" ];
      publish = {
        disable-publishing = false; # NixOS defaults to publishing nothing at all
        publish-addresses = true;
        publish-workstation = true;
      };
    };
    extraServiceFiles.smb = ''
      <?xml version="1.0" standalone='no'?>
      <!DOCTYPE service-group SYSTEM "avahi-service.dtd">
      <service-group>
        <name replace-wildcards="yes">%h</name>
        <service>
          <type>_smb._tcp</type>
          <port>445</port>
        </service>
      </service-group>
    '';
  };
}
