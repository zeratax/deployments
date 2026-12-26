# A security-watch scan on request, for the "Security Watch" folder in Pi Roam: its VM
# (roam/security-watch.nix) asks, the NAS scans. The weekly run (user-services.nix, Sunday 10:00) stays as
# it is; this one is only its first step, collect.py: no container updates, no notification, no report.
#
# The VM can do one thing: write a request file holding a number (`fresh-scan` in the VM). The path unit
# starts the scan as jonaa; nothing else from the VM reaches it. The answer is in
# /var/lib/security-watch-scan/results, read-only in the VM:
#   scan-<number>.log    ends with "scan complete", "scan refused: <why>" or "scan failed: <why>"
#   scan-<number>.json   what collect.py found; there only once the scan is complete
#
# - It works in a copy of the live checkout, because collect.py writes data/<day>.json beside itself: on a
#   Sunday that would replace the weekly run's file, its update results included.
# - Refused: more than 4 scans in 24 h, while the weekly run goes on, and on Sundays 08:00-10:15. Both use
#   the same lock and scanner cache, and the weekly run skips its week when the lock is taken.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  dir = "/var/lib/security-watch-scan";
  live = "/home/jonaa/projects/security-watch";
  requestFile = "${dir}/request/request";
  maxPerDay = 4;
  keepDays = 30;

  # Root, only to take the file from a directory that belongs to the VM's user. Nothing but ten digits
  # gets through, so whatever the file is or links to can't leak or become a path.
  takeRequest = pkgs.writeShellScript "security-watch-scan-take" ''
    set -u
    PATH=${lib.makeBinPath [ pkgs.coreutils ]}
    id=
    if [ -f ${requestFile} ] && [ ! -L ${requestFile} ]; then
      id=$(timeout 5 head -c 10 ${requestFile} | tr -d '\0')
    fi
    rm -rf --one-file-system -- ${requestFile}
    if ! [[ $id =~ ^[0-9]{10}$ ]]; then
      echo "not a request: expected ten digits" >&2
      exit 1
    fi
    if [ -e ${dir}/results/scan-$id.log ]; then
      echo "request $id was answered already" >&2
      exit 1
    fi
    echo "$id" >"$RUNTIME_DIRECTORY/id"
    chmod 0644 "$RUNTIME_DIRECTORY/id"
  '';

  scan = pkgs.writeShellScript "security-watch-scan" ''
    set -u
    id=$(cat "$RUNTIME_DIRECTORY/id")
    results=${dir}/results
    work=${dir}/work
    exec >>"$results/scan-$id.log" 2>&1
    refuse() {
      echo "scan refused: $1"
      exit 0
    }
    fail() {
      echo "scan failed: $1"
      exit 1
    }

    find "$results" -maxdepth 1 -name 'scan-*' -mtime +${toString keepDays} -delete
    now=$(date '+%u%H%M')
    if [ "$now" -ge 70800 ] && [ "$now" -lt 71015 ]; then
      refuse "the weekly scan runs on Sunday at 10:00, wait for that one"
    fi
    recent=$(find "$results" -maxdepth 1 -name 'scan-*.log' -mmin -1440 -exec grep -l '^scan started' {} + | wc -l)
    if [ "$recent" -ge ${toString maxPerDay} ]; then
      refuse "already $recent scans in the last 24 hours"
    fi
    mkdir -p ${live}/data
    exec 9>${live}/data/.run.lock
    flock -n 9 || refuse "the weekly run is going on, use its result"

    echo "scan started $(date '+%F %T')"
    rm -rf "$work/repo" "$work/data"/*.json
    mkdir -p "$work/repo" "$work/data"
    tar -C ${live} --exclude=./.git --exclude=./.jj --exclude=./data -cf - . | tar -C "$work/repo" -xf - \
      || fail "could not copy ${live}"
    ln -s ../data "$work/repo/data"
    "$work/repo/collect.py" || fail "collect.py ended with $?"
    set -- "$work/data"/*.json
    [ $# -eq 1 ] && [ -s "$1" ] || fail "collect.py left no result"
    install -m 0644 "$1" "$results/.scan-$id.json" && mv "$results/.scan-$id.json" "$results/scan-$id.json" \
      || fail "could not store the result"
    echo "scan complete $(date '+%F %T')"
  '';

  # A scan that was stopped from outside (its time limit, a shutdown) must say so too, or the VM waits on.
  lastWord = pkgs.writeShellScript "security-watch-scan-last-word" ''
    [ -s "$RUNTIME_DIRECTORY/id" ] || exit 0
    log=${dir}/results/scan-$(cat "$RUNTIME_DIRECTORY/id").log
    grep -qE '^scan (complete|refused|failed)' "$log" 2>/dev/null || echo "scan failed: $SERVICE_RESULT" >>"$log"
  '';
in
{
  systemd.tmpfiles.rules = [
    "d ${dir} 0755 root root -"
    "d ${dir}/request 0700 roam roam -"
    "d ${dir}/results 0755 jonaa admin -"
    "d ${dir}/work 0700 jonaa admin -"
  ];

  systemd.paths.security-watch-scan = {
    description = "A security-watch scan was requested";
    wantedBy = [ "multi-user.target" ];
    pathConfig.PathExists = requestFile;
  };

  systemd.services.security-watch-scan = {
    description = "security-watch scan on request (collect.py only: reads, changes nothing)";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    unitConfig.RequiresMountsFor = [
      "/home/jonaa"
      "/volume2"
    ];
    startLimitIntervalSec = 0; # a hit limit would leave the path unit failed; the script counts itself
    restartIfChanged = false; # a deploy doesn't cut a scan off
    # As the weekly unit in user-services.nix: collect.py is a nix-shell script and calls what it finds.
    path = [
      "/run/current-system/sw"
      config.nix.package
      config.virtualisation.docker.package
      pkgs.git
      pkgs.bash
      pkgs.python3
      pkgs.coreutils
      pkgs.findutils
      pkgs.gnugrep
      pkgs.gnutar
      pkgs.util-linux
      pkgs.gawk
      pkgs.curl
    ];
    environment.NIX_PATH = lib.concatStringsSep ":" config.nix.nixPath;
    serviceConfig = {
      Type = "oneshot";
      User = "jonaa";
      RuntimeDirectory = "security-watch-scan";
      ExecStartPre = "+${takeRequest}";
      ExecStart = scan;
      ExecStopPost = lastWord;
      TimeoutStartSec = "2h"; # it takes about 30 min; two hours end before the weekly run
      Nice = 10;
      IOSchedulingClass = "idle";
    };
  };
}
