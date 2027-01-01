# NixOS VM tests (and the unit tests) for the NAS config:
#   nix build path:.#checks.x86_64-linux.<name> -L
# What each one proves, and what none of them can: ../TESTS.md. `pkgs` is the NAS's own
# nixpkgs (flake input nixpkgs-nas, with pkgs/overlay.nix), so the tests run what the box runs.
{ pkgs, inputs }:
{
  # Storage, users, Samba and #recycle retention on a replica of the real disk stack, through
  # the phase-4 UGACL flag clear.
  nas-base = import ./base.nix { inherit pkgs inputs; };
  # The ported restic units and scripts: USB tier 1, offsite copy over sftp, lock deferral, and
  # the direct upload of the irreplaceable set with the prunes that wait for it.
  restic-backup = import ../backup/test.nix { inherit pkgs inputs; };
  # jonaa's user units in a lingering user manager, and the two ported watchdogs.
  user-services = import ../user-scripts/test.nix { inherit pkgs inputs; };
  # dockerd 29 on a data-root written by docker 25; Requisite on the pools.
  docker = import ../docker-test.nix { inherit pkgs inputs; };
  # Fan curves and the fan daemon against a fake sysfs (python unit tests, no VM).
  fans = import ../fans-test.nix { inherit pkgs; };
  # Pushes end to end: non-blocking hand-off, retries, the fan daemon's alert from its sandbox.
  notify = import ./notify.nix { inherit pkgs inputs; };
  # auto-deploy.nix: lanes, holds, statuses and real switches against stand-ins for GitHub and
  # FlakeHub.
  auto-deploy = import ./auto-deploy.nix { inherit pkgs inputs; };
  # archive-browser's NixOS module: backend, caddy UI + proxy + SPA fallback, nothing on 80/443,
  # timers, oneshots and the healthcheck restarting a SIGSTOPped backend.
  archive-browser = import ./archive-browser.nix { inherit pkgs inputs; };
  # Immich native (STAGE-B row 10): module, /data bind, hold-back stamp, postgres 18 + VectorChord.
  immich = import ./immich.nix { inherit pkgs inputs; };
  # Jellyfin native (STAGE-B row 9): the whole move from a root Jellyfin, back, and an upgrade's dump.
  jellyfin = import ./jellyfin.nix { inherit pkgs inputs; };
  # Paperless native (STAGE-B row 11): module, hold-back stamp, prepare refusals, OCR, Tika +
  # Gotenberg, the scanner over SMB into consume, SMB's view of media.
  paperless = import ./paperless.nix { inherit pkgs inputs; };
  # jellystat native (STAGE-B row 12): restore stamp, a task (backup) running through the worker
  # threads with our backend/ wrapper, and nixpkgs' stock wrapper still failing it.
  jellystat = import ./jellystat.nix { inherit pkgs inputs; };
  # Caddy + CrowdSec native (STAGE-B row 3): fake ACME (pebble) DNS-01 with the per-zone tokens,
  # the edge gate, every route, Home Assistant over verified TLS, :80, zellij, the firewall bouncer.
  caddy = import ./caddy.nix { inherit pkgs inputs; };
  # sso.nix: LLDAP + Authelia, provisioning, a real login, restarts.
  sso = import ./sso.nix { inherit pkgs inputs; };
  # Passkeys, with a virtual one in Chromium: adding it, and logging in with it, also into an app.
  sso-passkey = import ./sso-passkey.nix { inherit pkgs inputs; };
  # sso-immich.nix: a real Immich login through a real Authelia, and who is kept out.
  sso-immich = import ./sso-immich.nix { inherit pkgs inputs; };
  # sso-paperless.nix: the same for Paperless, where people link their account once.
  sso-paperless = import ./sso-paperless.nix { inherit pkgs inputs; };
  # sso-jellyfin.nix: the same for Jellyfin and its SSO plugin, in a real browser.
  sso-jellyfin = import ./sso-jellyfin.nix { inherit pkgs inputs; };
  # The dashboard's logic: connection table, attribution, sums, health, refusals (no VM).
  dashboard-unit = import ../dashboard-test.nix { inherit pkgs; };
  # The dashboard's page in WebKit and Chromium: loads, fits, and doesn't jump while its data changes (no VM).
  dashboard-page = import ../dashboard-page-test.nix { inherit pkgs; };
  # dashboard.nix for real: login through Authelia, start/stop/restart of units, user units and containers,
  # and whose connection is whose, also inside a VPN container's network.
  dashboard = import ./dashboard.nix { inherit pkgs inputs; };
  # security-watch-scan.nix with a stand-in for collect.py: request, result, and every refusal.
  security-watch-scan = import ./security-watch-scan.nix { inherit pkgs; };
  # nix-limits.nix: an endless build fails, the box stays usable. Not on the NAS itself.
  nix-limits = import ./nix-limits.nix { inherit pkgs; };
  # roam/vm.nix: a deploy restarts a VM while Roam keeps reconnecting to it.
  roam-vm-switch = import ./roam-vm-switch.nix { inherit pkgs; };
  # roam/vm.nix: a VM that hangs at its start is killed and started again.
  roam-vm-hung = import ./roam-vm-hung.nix { inherit pkgs; };
  # roam/projects.nix: the list decides the token and the notes of a running VM's shares.
  roam-projects = import ./roam-projects.nix { inherit pkgs; };
  # roam/archive-browser-db.nix: the copy of the archive's databases for test servers.
  roam-archive-db = import ./roam-archive-db.nix { inherit pkgs; };
  # roam/dev-shell.nix: the dev shell for every command in a folder VM (no VM).
  roam-dev-shell = import ./roam-dev-shell.nix { inherit pkgs; };
  # The kexec dry-run image on a replica: every disk stays byte-identical, md/LVM/btrfs only on
  # RAM COW overlays, NIC naming, watchdog arming, dead-man and thermal-guard reboots.
  dryrun = import ../dryrun/test.nix { inherit pkgs inputs; };
  # The cutover installer on the same replica: 00-06, both rollbacks (before 05, and with the
  # system-disk image), the first boot of the installed system by UEFI, the rescue entry.
  installer = import ../installer/test.nix { inherit pkgs inputs; };
}
