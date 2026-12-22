# Native tailscale (STAGE-B row 1), replacing the tailscale/tailscale container (userspace
# networking, host net, state in /volume2/docker/tailscale/state).
#
# Kernel TUN now: a real tailscale0 with the tailnet IP, so inbound tailnet traffic reaches host
# services (the container's userspace mode only delivered `tailscale serve` targets). The firewall
# treats tailscale0 like any other interface: the tailnet gets exactly the ports the LAN gets
# (network.nix / docker.nix / the modules), no trustedInterfaces. Subnet route + exit node
# forwarding: useRoutingFeatures = "server" (ip_forward, loose rp_filter); tailscaled's own
# ts-forward chain sits in front of docker's FORWARD DROP.
#
# Cutover (one-off, as root): `docker compose stop` in /volume2/docker/tailscale (keep it), copy
# the state dir over (node identity ugreen-nas, serve rules, certs), then start tailscaled:
#   cp -a /volume2/docker/tailscale/state/{tailscaled.state,certs,files,profile-data} /var/lib/tailscale/
#   touch /var/lib/tailscale/.migrated && systemctl start tailscaled tailscaled-set
# Until the stamp exists tailscaled does not start, so it cannot register a fresh node or fight the
# container. Rollback: stop tailscaled, `docker compose start`.
{ ... }:
{
  services.tailscale = {
    enable = true;
    useRoutingFeatures = "server";
    # The container's flags. `set` (not `up`): the node is already logged in through the copied state.
    extraSetFlags = [
      "--advertise-exit-node"
      "--advertise-routes=192.168.178.0/24"
      "--accept-dns=false"
      # The container's hostname; the OS one is `nas`, and the machine name (MagicDNS
      # ugreen-nas.pigeon-carp.ts.net, serve URLs, bookmarks) follows the reported hostname.
      "--hostname=ugreen-nas"
    ];
  };

  systemd.services.tailscaled.unitConfig.ConditionPathExists = "/var/lib/tailscale/.migrated";
  systemd.services.tailscaled-set.unitConfig.ConditionPathExists = "/var/lib/tailscale/.migrated";
}
