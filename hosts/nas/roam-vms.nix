# nas: VMs that Pi Roam's folders work in (microvm.nix), so a folder's agents run their commands
# in a machine of their own instead of as `roam` on the NAS (design: vault "hosts/nas/Pi Roam on
# NixOS"). One file per folder in roam/ (ordinary projects share one: roam/projects.nix): what it may see
# and reach; roam/vm.nix makes the VM from it.
#
# How Roam uses one: an SSH host "microvm - <folder>" in the folder's Settings (Host 127.0.0.1, Port
# 2200+<net>, User pi). Its public key is in the folder's file (authorizedKeys), nowhere else; the private
# half is a key file of roam's ("This machine's SSH setup") or in Roam's vault ("Pi's key"). At first use
# the server copies pi-env's daemon onto the VM; the agents' tools, terminals and Files then run there,
# while sessions, plugins and MCP server things stay in Roam.
#
# - Starts on first use: <name>-ssh.socket listens on 127.0.0.1; a connection starts microvm@<name>
#   and proxies to its sshd. Roam keeps its connection to a machine open, so the VM judges idleness
#   itself: nothing of pi's but sshd and pi-env for 30 min -> poweroff. The proxy stops with it
#   (BindsTo) and the socket waits for the next connection.
# - Hung at start (no sshd after 2 min): killed and started again; after 3 in a row a push, then a try an
#   hour. The console of the last one: /run/roam-vm-hung/<name>.log, for `roam` to read.
# - Shares (virtiofs; uid 1120 is roam on the NAS and pi in the VM, so files keep their owner): the
#   folder and its notes, as its file says; and for every VM the friction log ~/atlas/AGENTS/friction
#   (rw), the NAS's /nix/store (ro, with a writable overlay on a disk image, so `nix run` works),
#   /run/<name> (ro: the GitHub token), the sshd host key (ro, root's).
# - Network: a routed tap, 10.77.<net>.0/30, NAT out of lan0. The VM reaches the internet and the hosts
#   and ports its file names (one may be the NAS), nothing else: not the rest of the NAS, the LAN, Docker,
#   the tailnet, other VMs, no IPv6. Enforced in mangle PREROUTING, before Docker's DNAT and FORWARD's
#   ACCEPT policy.
# - GitHub: the Pi Roam Bot App, with a token of its own limited to the folder's repositories
#   (contents, pull requests; CI results to read), minted on the NAS every 45 min; the App's key never
#   enters the VM.
{ inputs, ... }:
{
  imports = [
    inputs.microvm.nixosModules.host
    ./roam/archive-browser.nix
    ./roam/archive-browser-api.nix
    ./roam/archive-browser-db.nix
    ./roam/arr-stack.nix
    ./roam/arr-stack-api.nix
    ./roam/homeassistant.nix
    ./roam/projects.nix
    ./roam/security-watch.nix
  ];

  microvm.host.installCommand = false; # it would bring a second Nix; the units are enough
  # KSM merges equal pages across VMs and host processes: a timing side channel between them, and
  # little to gain with a few small VMs.
  hardware.ksm.enable = false;
  # microvm.nix installs qemu-bridge-helper (cap_net_admin) with "allow all"; no VM here uses a bridge.
  environment.etc."qemu/bridge.conf".text = "# none: Pi Roam's VMs use routed taps (roam-vms.nix)\n";
}
