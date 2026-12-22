# home-briefing: bring merged pull requests from GitHub into the live checkout, every 10 min.
#
# home-briefing runs straight from the jj checkout ~/projects/home-briefing (backend + frontend
# with hot reload, user-services.nix), and the daily build (05:30, deploy/run_brief.sh) develops it
# there. Pull requests (Jona's, Pi Roam's household agents') are merged on GitHub; this fetches
# origin and, when main@origin has commits the checkout lacks, rebases the checkout's own revisions
# onto it, so hot reload makes them live. Dependency changes also reinstall/restart:
#   frontend/package*.json -> npm ci + restart the frontend
#   pyproject.toml, uv.lock -> restart the backend (uv run syncs on start)
#   flake.nix, flake.lock   -> restart both (new dev shell)
# On conflicts it restores the checkout (jj op restore) and fails, which pushes a notification
# (nas-notify); nothing changes until the conflict is resolved by hand or in a new PR.
# It skips while the daily build runs. A system unit as jonaa, not a user unit: nas-notify's token
# is root's, and only a system unit's OnFailure can use it.
{ config, lib, pkgs, ... }:
let
  user = "jonaa";
  proj = "/home/jonaa/projects/home-briefing";
  nix = "/run/current-system/sw/bin/nix";

  sync = pkgs.writeShellApplication {
    name = "home-briefing-sync";
    runtimeInputs = [ pkgs.jujutsu pkgs.git pkgs.coreutils pkgs.gnugrep pkgs.systemd pkgs.util-linux ];
    text = ''
      XDG_RUNTIME_DIR=/run/user/$(id -u)
      export XDG_RUNTIME_DIR
      cd ${proj}
      exec 9>"$XDG_RUNTIME_DIR/home-briefing-sync.lock"
      flock -n 9 || exit 0
      if systemctl --user is-active --quiet home-briefing-daily.service; then
        echo "daily build running, next time"; exit 0
      fi

      jj git fetch --remote origin --quiet
      incoming=$(jj log -r '::main@origin ~ ::@' --no-graph -T 'commit_id.short() ++ " " ++ description.first_line() ++ "\n"')
      [ -n "$incoming" ] || exit 0

      changed=$(jj diff --from 'fork_point(@ | main@origin)' --to main@origin --name-only)
      before=$(jj op log -n1 --no-graph -T 'self.id()')
      jj rebase --quiet -b @ -d main@origin
      conflicts=$(jj log -r 'conflicts() & (::@ ~ ::main@origin)' --no-graph -T 'change_id.short() ++ " "')
      if [ -n "$conflicts" ]; then
        jj op restore --quiet "$before"
        echo "NOT applied: the checkout's revisions $conflicts conflict with origin/main:"
        echo "$incoming"
        exit 1
      fi
      echo "applied:"; echo "$incoming"

      restart=""
      if echo "$changed" | grep -qE '^frontend/package(-lock)?\.json$'; then
        ${nix} develop ${proj} --command npm --prefix frontend ci --no-audit --no-fund
        restart="$restart home-briefing-frontend.service"
      fi
      if echo "$changed" | grep -qE '^(pyproject\.toml|uv\.lock)$'; then
        restart="$restart home-briefing-backend.service"
      fi
      if echo "$changed" | grep -qE '^flake\.(nix|lock)$'; then
        restart="home-briefing-backend.service home-briefing-frontend.service"
      fi
      if [ -n "$restart" ]; then
        # shellcheck disable=SC2086
        systemctl --user try-restart $restart
        echo "restarted:$restart"
      fi
    '';
  };
in
{
  imports = [ ./notify.nix ];

  systemd.services.home-briefing-sync = {
    description = "Apply merged home-briefing pull requests to the live checkout";
    after = [ "network-online.target" "user@1000.service" ];
    wants = [ "network-online.target" ];
    onFailure = [ config.nas.notify.onFailure ];
    unitConfig = {
      RequiresMountsFor = [ "/home/jonaa" ];
      AssertPathIsMountPoint = [ "/home/jonaa" ];
    };
    serviceConfig = {
      Type = "oneshot";
      User = user;
      ExecStart = lib.getExe sync;
      TimeoutStartSec = "15min";
    };
  };

  systemd.timers.home-briefing-sync = {
    description = "Run home-briefing-sync every 10 min";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "10min";
      OnUnitActiveSec = "10min";
      AccuracySec = "1min";
    };
  };
}
