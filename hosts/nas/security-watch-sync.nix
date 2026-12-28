# security-watch: bring merged pull requests from GitHub into the live checkout, every 10 min.
#
# The weekly run (user-services.nix) and the scans on request (security-watch-scan.nix) use the jj
# checkout ~/projects/security-watch as it is, so without this a merged change never reaches them. As
# home-briefing-sync.nix: fetch origin and, when main@origin has commits the checkout lacks, rebase the
# checkout's own revisions onto it. Nothing to restart: the next run starts from the new files.
# On conflicts it restores the checkout (jj op restore) and fails, which pushes a notification.
# It holds the runs' own lock while it changes files, and skips while one of them has it.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  live = "/home/jonaa/projects/security-watch";

  sync = pkgs.writeShellApplication {
    name = "security-watch-sync";
    runtimeInputs = [
      pkgs.jujutsu
      pkgs.git
      # origin's login, over ssh or through gh as git's credential helper
      pkgs.openssh
      pkgs.gh
      pkgs.coreutils
      pkgs.util-linux
    ];
    text = ''
      cd ${live}
      # Fails (and so pushes) at the first of several failures in a row, not every 10 minutes.
      failed="$STATE_DIRECTORY/failed"
      fail() {
        echo "$1"
        [ ! -e "$failed" ] || exit 0
        touch "$failed"
        exit 1
      }
      jj git fetch --remote origin --quiet || fail "could not fetch origin"
      incoming=$(jj log -r '::main@origin ~ ::@' --no-graph -T 'commit_id.short() ++ " " ++ description.first_line() ++ "\n"')
      if [ -z "$incoming" ]; then
        rm -f "$failed"
        exit 0
      fi

      # Only now: a weekly run that finds the lock taken skips its week.
      mkdir -p data
      exec 9>data/.run.lock
      if ! flock -n 9; then
        echo "a scan is running, next time"
        exit 0
      fi
      before=$(jj op log -n1 --no-graph -T 'self.id()')
      jj rebase --quiet -b @ -d main@origin
      conflicts=$(jj log -r 'conflicts() & (::@ ~ ::main@origin)' --no-graph -T 'change_id.short() ++ " "')
      if [ -n "$conflicts" ]; then
        jj op restore --quiet "$before"
        fail "NOT applied: the checkout's revisions $conflicts conflict with origin/main: $incoming"
      fi
      rm -f "$failed"
      echo "applied:"
      echo "$incoming"
    '';
  };
in
{
  imports = [ ./notify.nix ];

  systemd.services.security-watch-sync = {
    description = "Apply merged security-watch pull requests to the live checkout";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    onFailure = [ config.nas.notify.onFailure ];
    unitConfig = {
      RequiresMountsFor = [ "/home/jonaa" ];
      AssertPathIsMountPoint = [ "/home/jonaa" ];
    };
    serviceConfig = {
      Type = "oneshot";
      User = "jonaa";
      StateDirectory = "security-watch-sync";
      ExecStart = lib.getExe sync;
      TimeoutStartSec = "5min";
    };
  };

  systemd.timers.security-watch-sync = {
    description = "Run security-watch-sync every 10 min";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "10min";
      OnUnitActiveSec = "10min";
      AccuracySec = "1min";
    };
  };
}
