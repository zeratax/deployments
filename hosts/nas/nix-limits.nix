# What all Nix builds together may take. A build that starts processes without end or eats all memory fails; the
# NAS's services go on. Builds run in the cgroup of nix-daemon.service, whoever asked for them, so the limits of
# the asking service (pi-roam.service, a login) don't reach them. Test: tests/nix-limits.nix.
{ lib, ... }:
{
  systemd.services.nix-daemon.serviceConfig = {
    # Upstream: 1048576, which the whole box can't carry. Ordinary builds stay far below this.
    TasksMax = lib.mkForce 16384;
    # Of 32 GB. The largest VM tests need 8 to 14 GB (TESTS.md).
    MemoryMax = "16G";
    MemorySwapMax = "4G";
    # While others want the CPU or the disks, builds get a small share; alone, all of it. Default: 100.
    CPUWeight = 20;
    IOWeight = 20;
  };
}
