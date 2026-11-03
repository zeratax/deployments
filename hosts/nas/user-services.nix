# jonaa's systemd USER units, re-declared from the UGOS ~/.config/systemd/user (the originals, with
# their long why-comments, stay in ./ugos-original/user-units/). Same unit names, enabled exactly
# where they were enabled on UGOS, all restricted to jonaa. Differences from UGOS:
#  - nix:     /nix/var/nix/profiles/default/bin/nix -> the system nix
#  - python:  /usr/bin/python3 -> Nix python3 on PATH. The existing uv .venvs (uv-managed CPython)
#    stay: base.nix enables programs.nix-ld, so those generic-linux interpreters run. They want
#    /etc/ssl/cert.pem, which NixOS lacks: see the etc entry and SSL_CERT_FILE below.
#  - ffmpeg:  /usr/bin/ffmpeg (UGOS appstore Jellyfin build, 7.1.1-Jellyfin) -> pkgs.jellyfin-ffmpeg
#    (8.1.x, same fork; the closest nixpkgs has)
#  - shebangs: /bin/bash does not exist on NixOS, scripts are run through bash explicitly; every
#    unit has a PATH of exactly the tools it shells out to (a user unit has none of a login shell's)
#  - the three helper scripts (healthcheck, atlas-sync run/watchdog) are packaged from ./user-scripts
# A unit file in ~/.config/systemd/user would shadow the one generated here: CUTOVER-NOTES-services.md.
#
# After=/Wants=network-online.target is kept from the originals; the user manager has no such unit,
# so it is a no-op there (retries are what rides out a late network: Restart=, nix, uv).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  user = "jonaa";
  proj = "%h/projects"; # /home/jonaa/projects; %h is expanded by systemd
  nix = config.nix.package;
  nixBin = "${nix}/bin/nix";
  bash = lib.getExe pkgs.bash;
  python3 = lib.getExe pkgs.python3;
  docker = config.virtualisation.docker.package;
  systemd = config.systemd.package;

  net = [ "network-online.target" ];

  # In a user manager RequiresMountsFor= is only an After= (it cannot start system mounts) and does
  # nothing for a path without a mount unit; the assert is what refuses to start a unit whose data
  # lives on a pool that is just an empty directory.
  needs = paths: {
    RequiresMountsFor = paths;
    AssertPathIsMountPoint = paths;
  };
  pools = needs [
    "/home"
    "/volume1"
    "/volume2"
  ];

  # /etc/systemd/user is read by every user manager on the box (ingo, ...), hence ConditionUser.
  # Every unit also asserts /home: user@.service does not require it, and e.g. atlas-sync on an
  # unmounted /home would sync the whole vault into the root disk. Units with more to protect
  # override unitConfig with `pools` (/home included) or their own `needs`.
  mkUnit = lib.recursiveUpdate {
    unitConfig = {
      ConditionUser = user;
    }
    // needs [ "/home" ];
  };

  # `nix develop` of the project flakes (and nix-shell shebangs) needs nix and git; the dev shells
  # bring the rest (uv, node, jj, ...) except what the notes below say.
  nixTools = [
    nix
    pkgs.git
    pkgs.bash
  ];

  # For the units whose scripts and agents shell out to whatever they find (home-briefing's `docker ps`
  # and the daily agent's `curl`, security-watch's docker/flock/awk, ...): the whole system profile
  # first, the closest match to UGOS's /usr/bin. A string, not config.system.path: it follows the
  # running system and does not change the unit text with every package. The explicit tools after it
  # keep the units working where that profile lacks them.
  sysPath = "/run/current-system/sw";

  # The project dev shells (archive-browser, home-briefing) bring uv but no python; the .venvs hold
  # uv-managed CPython (runs through nix-ld). uv must never download a new interpreter behind our
  # back, and the Python stdlib's TLS (home-briefing's urllib HTTPS probes) needs a CA bundle:
  # that CPython looks for /etc/ssl/cert.pem and hashed /etc/ssl/certs, NixOS has neither, so point
  # it at the bundle explicitly (the etc entry below is the same fix for everything else).
  uvEnv = {
    UV_PYTHON_DOWNLOADS = "never";
    SSL_CERT_FILE = "/etc/ssl/certs/ca-certificates.crt";
  };
  uvTools = nixTools ++ [ pkgs.python3 ];

  # The archive-browser scanners shell out to ffmpeg/ffprobe by bare name (duration, thumbnails,
  # EBU R128) and their probe/loudness numbers were made with UGOS's /usr/bin/ffmpeg, a
  # 7.1.1-Jellyfin build (the app warns that swapping the ffmpeg changes them). nixpkgs' jellyfin-ffmpeg
  # is the same fork, 8.1.x, the closest there is (ffmpeg-headless is plain upstream).
  archiveTools = uvTools ++ [ pkgs.jellyfin-ffmpeg ];

  nixPath = lib.concatStringsSep ":" config.nix.nixPath; # for #!/usr/bin/env nix-shell scripts

  develop = dir: cmd: "${nixBin} develop ${proj}/${dir} --command ${cmd}";

  # The user-script packages keep the unit's PATH (inheritPath) on purpose: the healthcheck must
  # still restart a wedged backend when one of its optional diagnostics is missing.
  mkScript =
    args:
    pkgs.writeShellApplication (
      {
        bashOptions = [
          "nounset"
          "pipefail"
        ];
      }
      // args
    );
  scripts = {
    archive-browser-healthcheck = mkScript {
      name = "archive-browser-healthcheck";
      runtimeInputs = [
        pkgs.coreutils
        pkgs.gawk
        pkgs.gnugrep
        pkgs.gnused
        pkgs.curl
        pkgs.iproute2 # ss
        pkgs.procps # pgrep, ps
        systemd
      ];
      text = builtins.readFile ./user-scripts/archive-browser-healthcheck.sh;
    };
    atlas-sync-run = mkScript {
      name = "atlas-sync-run";
      # node for `ob` (an npm global in ~/.npm-global, `#!/usr/bin/env node`)
      runtimeInputs = [ pkgs.nodejs_22 ];
      text = builtins.readFile ./user-scripts/atlas-sync-run.sh;
    };
    atlas-sync-watchdog = mkScript {
      name = "atlas-sync-watchdog";
      runtimeInputs = [
        pkgs.coreutils
        pkgs.gawk
        pkgs.gnugrep
        systemd # systemctl --user, journalctl --user
      ];
      text = builtins.readFile ./user-scripts/atlas-sync-watchdog.sh;
    };
    # kmm-download.service used `/bin/bash -lc` to get nix onto PATH; a script is plainer.
    kmm-download = mkScript {
      name = "kmm-download";
      runtimeInputs = nixTools ++ [ pkgs.python3 ];
      text = ''
        # a durable TMPDIR so headless Chromium's shared memory survives the whole run
        mkdir -p "$TMPDIR"
        exec nix develop -c uv run python download.py --site kmm
      '';
    };
  };
in
{
  # The user units run `nix develop` on the project flakes. mkDefault: base.nix sets the same list
  # for the whole box (a second plain definition would only repeat both entries in nix.conf);
  # this keeps the module self-contained for its VM test.
  nix.settings.experimental-features = lib.mkDefault [
    "nix-command"
    "flakes"
  ];

  # The firewall ports of these LAN-facing dev servers (8234 5173 8244 5183 7788 8790) are opened by
  # network.nix, not here.

  # Python's TLS stack (the uv-managed CPython of the existing .venvs, but also anything else built
  # against OpenSSL defaults) looks for /etc/ssl/cert.pem and a hashed /etc/ssl/certs; NixOS has only
  # the bundle under certs/. Without this every HTTPS probe of home-briefing's collectors fails.
  environment.etc."ssl/cert.pem".source = "/etc/ssl/certs/ca-certificates.crt";

  # The project scripts called by the units still hardcode the Determinate-installer nix
  # (home-briefing deploy/run_brief.sh, security-watch deploy/run.sh, audio2funscript
  # review/deploy.sh). Keep them working until they are fixed in their repos, then drop this rule.
  # /nix/var/nix/profiles/default is on login PATH anyway (environment.profiles), so this is just
  # the system nix again.
  systemd.tmpfiles.rules = [ "L+ /nix/var/nix/profiles/default - - - - ${nix}" ];

  # systemd-tmpfiles-clean.timer (daily; ages /volume2/tmp via ~/.config/user-tmpfiles.d/tmp.conf)
  # is enabled by NixOS itself (systemd.user.tmpfiles.enable, default on): nothing to declare.

  systemd.user = {
    targets = {
      archive-browser = mkUnit {
        description = "Archive Browser (backend + frontend, hot-reload)";
        # Start/stop both dev servers together: `systemctl --user start archive-browser.target`
        wants = [
          "archive-browser-backend.service"
          "archive-browser-frontend.service"
        ];
        wantedBy = [ "default.target" ];
      };
      home-briefing = mkUnit {
        description = "Home Briefing (backend + frontend, hot-reload)";
        wants = [
          "home-briefing-backend.service"
          "home-briefing-frontend.service"
        ];
        wantedBy = [ "default.target" ];
      };
    };

    services = {
      # ── archive-browser ──────────────────────────────────────────────────────────────────────
      archive-browser-backend = mkUnit {
        description = "Archive Browser backend (FastAPI, hot-reload)";
        after = net;
        wants = net;
        partOf = [ "archive-browser.target" ];
        wantedBy = [ "archive-browser.target" ];
        path = archiveTools;
        environment = uvEnv;
        unitConfig = pools;
        serviceConfig = {
          Type = "simple";
          WorkingDirectory = "${proj}/archive-browser";
          # --timeout-graceful-shutdown: a reload otherwise waits forever on an open /media stream
          # (paused video on the phone) and the API hangs (2026-10-02).
          # --reload-dir backend: without it the watcher rglobs the whole working directory (data/,
          # 100+ node_modules) every 0.25 s, i.e. burns ~40% of a core for nothing (2026-10-25).
          ExecStart = develop "archive-browser" (
            "uv run uvicorn backend.main:app --reload --reload-dir backend"
            + " --host 0.0.0.0 --port 8234 --timeout-graceful-shutdown 5"
          );
          Restart = "on-failure";
          RestartSec = 3;
          # uvicorn --reload spawns a watcher + worker; keep them in one cgroup.
          KillMode = "control-group";
          TimeoutStopSec = 20;
        };
      };

      archive-browser-frontend = mkUnit {
        description = "Archive Browser frontend (Vite dev server, hot-reload)";
        after = net;
        wants = net;
        partOf = [ "archive-browser.target" ];
        wantedBy = [ "archive-browser.target" ];
        path = nixTools;
        unitConfig = pools;
        serviceConfig = {
          Type = "simple";
          WorkingDirectory = "${proj}/archive-browser/frontend";
          # node/npm come from the project's dev shell; vite is a project dep. Proxies /api + /media
          # to :8234.
          ExecStart = develop "archive-browser" "npm run dev";
          Restart = "on-failure";
          RestartSec = 3;
          KillMode = "control-group";
          TimeoutStopSec = 20;
        };
      };

      # Restarts the backend when it has wedged (listening socket kept, nobody answering), which
      # systemd cannot see on its own. Not PartOf the target: it must keep watching when someone
      # stops the target by hand. No pool assert (only /home): if the pools are gone the backend is, too.
      archive-browser-healthcheck = mkUnit {
        description = "Restart the Archive Browser backend if it has wedged";
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${scripts.archive-browser-healthcheck}/bin/archive-browser-healthcheck";
        };
      };

      archive-embed = mkUnit {
        description = "Archive nightly incremental — transcript import + embeddings build";
        after = net;
        wants = net;
        path = archiveTools;
        # rich.Console has no tty under systemd and falls back to 80 columns, which wraps the
        # one-line "Done in ..., embedded N, skipped ..." summary and breaks `journalctl | grep Done`.
        environment = uvEnv // {
          COLUMNS = "300";
        };
        unitConfig = pools;
        serviceConfig = {
          Type = "oneshot";
          WorkingDirectory = "${proj}/archive-browser";
          # Two incremental, idempotent steps in order (transcript import, then embeddings); if the
          # first fails systemd skips the second for tonight.
          ExecStart = [
            (develop "archive-browser" "uv run python -m backend.scanners --transcripts")
            (develop "archive-browser" "uv run python -m backend.embeddings build")
          ];
          # Polite to the live backend (same box, same DB, same Ollama).
          Nice = 15;
          IOSchedulingClass = "best-effort";
          IOSchedulingPriority = 7;
          # A backlog after a big catch-up run on kaine can take many hours on the iGPU; the default
          # 90 s would kill the oneshot mid-backlog. The build always terminates by itself.
          TimeoutStartSec = "infinity";
        };
      };

      archive-enrich = mkUnit {
        description = "Archive reddit-enrich — nightly chunk of the Arctic Shift backlog";
        after = net;
        wants = net;
        path = archiveTools;
        environment = uvEnv;
        unitConfig = pools;
        serviceConfig = {
          Type = "oneshot";
          WorkingDirectory = "${proj}/archive-browser";
          # --max-seconds chunks the run (rows commit individually, the next night resumes);
          # --subreddits gonewildaudio holds 4,689 of the 4,695 enriched rows; --min-delay 6
          # because 3 s drew Arctic Shift's 422 throttle, and a throttled lookup is recorded as
          # "not found", i.e. being too fast corrupts the signal.
          ExecStart = develop "archive-browser" (
            "uv run python -m backend.archiver reddit-enrich"
            + " --subreddits gonewildaudio --min-delay 6 --max-seconds 4800"
          );
          # Carry what the enrich found over to archive.db. The leading `-` keeps a failed sync from
          # failing the enrich run (its rows are committed; tomorrow retries the sync).
          ExecStartPost =
            "-"
            + develop "archive-browser" "uv run python -m backend.scripts.backfill_reddit_links --local --run";
          # Backstop only (the run stops itself at 4800 s). TimeoutStartSec, not RuntimeMaxSec:
          # systemd ignores RuntimeMaxSec for Type=oneshot.
          TimeoutStartSec = 5700;
        };
      };

      archive-watch = mkUnit {
        description = "Archive watch — daily Reddit author check and auto-archive";
        after = net;
        wants = net;
        path = archiveTools;
        environment = uvEnv;
        unitConfig = pools;
        serviceConfig = {
          Type = "oneshot";
          WorkingDirectory = "${proj}/archive-browser";
          ExecStart = develop "archive-browser" "uv run python -m backend.archiver watch-run";
        };
      };

      # ── atlas vault sync ─────────────────────────────────────────────────────────────────────
      atlas-sync = mkUnit {
        description = "atlas Obsidian vault continuous sync (obsidian-headless)";
        after = net;
        wants = net;
        wantedBy = [ "default.target" ];
        serviceConfig = {
          Type = "simple";
          ExecStart = "${scripts.atlas-sync-run}/bin/atlas-sync-run";
          Restart = "on-failure";
          RestartSec = 30;
        };
      };

      atlas-sync-watchdog = mkUnit {
        description = "Watchdog for atlas-sync (restart it if it wedges silently)";
        # Only meaningful when the thing it guards is loaded.
        after = [ "atlas-sync.service" ];
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${scripts.atlas-sync-watchdog}/bin/atlas-sync-watchdog";
        };
      };

      # ── home-briefing ────────────────────────────────────────────────────────────────────────
      home-briefing-backend = mkUnit {
        description = "Home Briefing backend (FastAPI, hot-reload)";
        after = net;
        wants = net;
        partOf = [ "home-briefing.target" ];
        wantedBy = [ "home-briefing.target" ];
        path = [
          sysPath
        ]
        ++ uvTools
        ++ [
          docker
          pkgs.curl
        ];
        environment = uvEnv;
        serviceConfig = {
          Type = "simple";
          WorkingDirectory = "${proj}/home-briefing";
          ExecStart = develop "home-briefing" "uv run uvicorn backend.app:app --reload --host 0.0.0.0 --port 8244";
          Restart = "on-failure";
          RestartSec = 3;
          KillMode = "control-group";
          TimeoutStopSec = 20;
        };
      };

      home-briefing-frontend = mkUnit {
        description = "Home Briefing frontend (Vite dev server, hot-reload)";
        after = net;
        wants = net;
        partOf = [ "home-briefing.target" ];
        wantedBy = [ "home-briefing.target" ];
        path = [ sysPath ] ++ nixTools;
        serviceConfig = {
          Type = "simple";
          WorkingDirectory = "${proj}/home-briefing/frontend";
          # node/npm come from the project's dev shell; proxies /api -> :8244 (see vite.config.ts).
          ExecStart = develop "home-briefing" "npm run dev";
          Restart = "on-failure";
          RestartSec = 3;
          KillMode = "control-group";
          TimeoutStopSec = 20;
        };
      };

      # No pool assert: this is the dashboard that reports a dead pool, it has to start without one.
      home-briefing-daily = mkUnit {
        description = "Home Briefing daily build (collect data + evolve the page)";
        after = net;
        # run_brief.sh: nix develop (uv, jj, claude from the dev shell), systemctl try-restart, awk;
        # the agent it starts verifies its work with docker and curl.
        path = [
          sysPath
        ]
        ++ uvTools
        ++ [
          pkgs.jujutsu
          pkgs.gawk
          docker
          pkgs.curl
        ];
        environment = uvEnv;
        serviceConfig = {
          Type = "oneshot";
          WorkingDirectory = "${proj}/home-briefing";
          ExecStart = "${bash} ${proj}/home-briefing/deploy/run_brief.sh";
          TimeoutStartSec = 1800;
        };
      };

      # ── media-encoder ────────────────────────────────────────────────────────────────────────
      # Was `/volume2/docker/media-encoder/result/bin/media-encoder`: a `nix build` gc-root symlink
      # into the OLD store, dangling after the reinstall. That wrapper is nothing but nodejs_22 and
      # the docker CLI on PATH around `node src/server.mjs` (flake.nix there), so the unit runs that
      # directly: no nix evaluation or network at start, no gc-root to keep alive, and edits to
      # src/ take effect on restart. The project's flake.nix stays the way to run it by hand.
      media-encoder = mkUnit {
        description = "NAS Media Encoder (Jellyfin library -> TV-friendly MP4 web app)";
        after = net;
        wants = net;
        wantedBy = [ "default.target" ];
        # docker: it execs ffmpeg inside the jellyfin container (VAAPI); jonaa is in the docker group.
        path = [
          pkgs.nodejs_22
          docker
        ];
        environment = {
          ME_PORT = "7788";
          DOCKER_HOST = "unix:///var/run/docker.sock";
        };
        # Reads /volume1/Media, writes /volume1/Media/encodes, source lives on /volume2.
        unitConfig = pools;
        serviceConfig = {
          ExecStart = "${pkgs.nodejs_22}/bin/node /volume2/docker/media-encoder/src/server.mjs";
          Restart = "on-failure";
          RestartSec = 3;
        };
      };

      # ── a2f review ───────────────────────────────────────────────────────────────────────────
      # The binary is a nix profile that review/deploy.sh (audio2funscript repo) builds; it has to be
      # rebuilt after the reinstall, see CUTOVER-NOTES-services.md.
      a2f-review = mkUnit {
        description = "a2f review server";
        wantedBy = [ "default.target" ];
        serviceConfig = {
          ExecStart = lib.concatStringsSep " " [
            "%h/.local/state/a2f-review/profile/bin/a2f-review"
            "--port 8790"
            "--data %h/a2f-data"
            "--db %h/a2f-data/review/review.db"
            "--token-file %h/a2f-data/review/token"
            "--handy-key-file %h/.config/a2f-review/handy-app-key"
            "--allowed-origins http://192.168.178.161:8790"
          ];
          Restart = "on-failure";
        };
      };

      # ── security-watch ───────────────────────────────────────────────────────────────────────
      security-watch = mkUnit {
        description = "security-watch weekly check (collect + low-risk auto-update + agent report)";
        after = net;
        # deploy/run.sh and its collect.py/update.py/notify.py (#!/usr/bin/env nix-shell): nix-shell
        # + NIX_PATH, python3, docker (inspect, compose up for the auto-update), flock, curl.
        path = [
          sysPath
        ]
        ++ nixTools
        ++ [
          pkgs.python3
          pkgs.util-linux
          pkgs.gawk
          pkgs.curl
          pkgs.jujutsu
          docker
        ];
        environment = {
          NIX_PATH = nixPath;
          # BURN-IN ONLY, remove after `nas-cutover-first-boot --finalize` (installer RUNBOOK):
          # a real run pulls and recreates allowlisted containers and prunes their :sw-rollback
          # images, which would break a later rollback to UGOS (images gone, databases migrated
          # forward).
          DRY_RUN = "1";
        };
        # It recreates containers from the compose dirs on pool2.
        unitConfig = needs [
          "/home"
          "/volume2"
        ];
        serviceConfig = {
          Type = "oneshot";
          WorkingDirectory = "${proj}/security-watch";
          ExecStart = "${bash} ${proj}/security-watch/deploy/run.sh";
          TimeoutStartSec = 10800;
        };
      };

      # ── declared, NOT enabled (they were not on UGOS either) ─────────────────────────────────
      # To enable one, add `wantedBy` (default.target / timers.target): generated units have no
      # [Install] section, so there is no `systemctl --user enable` for them (unlike on UGOS).
      solar-gpu-waker = mkUnit {
        description = "Solar-gpu-waker (WoL kaine from the NAS when solar surplus returns)";
        serviceConfig = {
          Type = "simple";
          EnvironmentFile = "%h/.config/solar-gpu-waker/config.env";
          ExecStart = "${python3} %h/.local/bin/solar-gpu-waker.py";
          Restart = "always";
          RestartSec = 30;
        };
      };

      solar-gpu-check = mkUnit {
        description = "Solar-gpu-guard daily self-check (did kaine wake on solar today?)";
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${python3} %h/.local/bin/solar-gpu-check.py";
        };
      };

      # Manual only (`systemctl --user start kmm-download`), no timer on UGOS.
      kmm-download = mkUnit {
        description = "KMM weekly download (download.py --site kmm) — runs after the weekly quota resets";
        wants = net;
        after = net;
        environment = uvEnv // {
          TMPDIR = "%h/.cache/pf-tmp";
        };
        serviceConfig = {
          Type = "oneshot";
          WorkingDirectory = "${proj}/pf";
          ExecStart = "${scripts.kmm-download}/bin/kmm-download";
          StandardOutput = "append:${proj}/pf/logs/kmm-download.log";
          StandardError = "append:${proj}/pf/logs/kmm-download.log";
          TimeoutStartSec = "6h";
        };
      };
    };

    timers = {
      # The backend takes ~30 s to come up through `nix develop`; 2 min after login, then every
      # minute. Fixed cadence: skipping while the machine slept is correct.
      archive-browser-healthcheck = mkUnit {
        description = "Probe the Archive Browser backend every minute";
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnStartupSec = "2min";
          OnUnitActiveSec = "1min";
          AccuracySec = "10s";
        };
      };

      # 06:30 (+ up to 20 min), after archive-watch (05:10 + 20 min) so freshly watched items
      # already have rows. Persistent: transcripts and embeddings accumulate real work every day.
      archive-embed = mkUnit {
        description = "Nightly transcript import + embeddings build timer";
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnCalendar = "*-*-* 06:30:00";
          RandomizedDelaySec = "20m";
          Persistent = true;
        };
      };

      # 02:30 (+ up to 20 min): clear of archive-watch (05:10), which hits the same Arctic Shift
      # quota; concurrent selftext searches provoke the 422 throttle. Deliberately NOT Persistent:
      # a missed night costs nothing, and a catch-up could land inside the watch run's window.
      archive-enrich = mkUnit {
        description = "Nightly reddit-enrich backlog timer";
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnCalendar = "*-*-* 02:30:00";
          RandomizedDelaySec = "20m";
          Persistent = false;
        };
      };

      # Daily at 05:10 (+ up to 20 min, polite to the shared Arctic Shift quota).
      archive-watch = mkUnit {
        description = "Daily archive watch timer";
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnCalendar = "*-*-* 05:10:00";
          RandomizedDelaySec = "20m";
          Persistent = true;
        };
      };

      # 10-minute cadence against a 15-minute silence window: worst-case detection ~25 min, versus
      # the 2.5 days the wedge of 2026-08-02 went unnoticed.
      atlas-sync-watchdog = mkUnit {
        description = "Check every 10 min that atlas-sync is still actually syncing";
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "5min";
          OnUnitActiveSec = "10min";
          AccuracySec = "1min";
        };
      };

      home-briefing-daily = mkUnit {
        description = "Run the Home Briefing daily build at 05:30 (after home-check's 05:00 run)";
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnCalendar = "*-*-* 05:30:00";
          Persistent = true;
        };
      };

      security-watch = mkUnit {
        description = "Run security-watch weekly, Sunday 10:00";
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnCalendar = "Sun *-*-* 10:00:00";
          Persistent = true;
        };
      };

      # declared, NOT enabled (no wantedBy), as on UGOS
      solar-gpu-check = mkUnit {
        description = "Run the solar-gpu-guard self-check daily at 13:30";
        timerConfig = {
          OnCalendar = "*-*-* 13:30:00";
          Persistent = true;
        };
      };
    };
  };
}
