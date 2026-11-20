# NAS: FlakeHub Cache, CI and pull deploys

## Pieces

| Piece | Where | State |
|---|---|---|
| Determinate Nix, FlakeHub Cache as a substituter | `default.nix` imports `inputs.determinate.nixosModules.default` | in the config; needs a login on the box |
| CI build of `nixosConfigurations.nas`, pushed to FlakeHub Cache | `.github/workflows/nas.yml`, job `build` | runs on pushes to `nas-nixos` / `nas-deploy` |
| Private FlakeHub release with resolved store paths | same workflow, job `publish` | only on pushes to `nas-deploy`, only after `build` passed |
| Pull deploy timer | `auto-deploy.nix`, `nas.autoDeploy` | off; `action = "dry-activate"` by default |

## One-time setup

1. **Log the NAS in to FlakeHub** (as root, by a person; the token never goes into this repo):

   ```bash
   sudo determinate-nixd login
   ```

   Check: `nix config show | grep substituters` lists `https://cache.flakehub.com/`, and
   `/nix/var/determinate/netrc` exists. Device tokens last at most 90 days
   (`determinate-nixd auth token device list`), so the login has to be repeated; the deploy unit
   says so in its log when the netrc is missing.
2. **Private input:** CI fetches `archive-browser` (private, `git+ssh`). Create a read-only deploy key
   on that repository and store its private half as the Actions secret `ARCHIVE_BROWSER_DEPLOY_KEY`
   of this repository.
3. **FlakeHub org:** the FlakeHub GitHub app must be installed for the owner, on a plan with
   FlakeHub Cache and private flakes.

### First switch to Determinate Nix

The running system has plain Nix, which does not know Determinate's cache yet. The first build
or switch needs it as an extra substituter, or Determinate Nix and its dependencies are compiled
from source:

```bash
--option extra-substituters https://install.determinate.systems \
--option extra-trusted-public-keys cache.flakehub.com-3:hJuILl5sVK4iKm86JzgdXW12Y2Hwd5G07qKtHTOcDCM=
```

These options are not passed on through `ssh-ng://` stores: give them to the NAS's own
`nix-store --realise` (or put them in `nix.custom.conf` for one build).

## Building changes on the NAS (development loop)

Evaluate on the workstation, build and activate on the NAS. Only `.drv` files and flake sources
land in the workstation's store; the NAS closure stays on the NAS.

```bash
nixos-rebuild switch --flake .#nas \
  --target-host root@192.168.178.161 --build-host root@192.168.178.161
```

Use `build`, `test` or `dry-activate` in place of `switch` as needed; with `--build-host` equal
to `--target-host` nothing is copied back. A build only, without activating anything:

```bash
nix build --eval-store auto --store ssh-ng://root@192.168.178.161 --no-link --print-out-paths \
  .#nixosConfigurations.nas.config.system.build.toplevel
```

Once CI has built a commit, the NAS substitutes it from FlakeHub Cache instead of building.

## Pull deploys

### Flow

1. Push a commit to `nas-deploy` (usually a fast-forward to a `nas-nixos` commit that CI already built).
2. CI builds `nixosConfigurations.nas` and pushes the closure to FlakeHub Cache.
3. The `publish` job publishes a private release `zeratax/deployments/0.1.<commit count>` with
   `include-output-paths: true`, so FlakeHub knows the store path of each output.
4. On the NAS, `nas-auto-deploy.timer` (every 15 min) runs `nas-auto-deploy`:
   - takes `/run/nas-auto-deploy.lock` and skips quietly while a backup, offsite copy, scrub or
     another `switch-to-configuration` runs. Manual deploys can take the same lock
     (`flock /run/nas-auto-deploy.lock …`);
   - `fh resolve zeratax/deployments/0.1#nixosConfigurations.nas` gives the newest release's store
     path; if it is the running system, it stops. If `fh resolve` fails (no login, expired token)
     it sends one push and waits for the login;
   - realises it with `max-jobs 0`, so the path must come from the cache, and nothing is built or
     evaluated on the box;
   - **refuses** a release that changes Immich, Paperless, PostgreSQL, Jellyfin or docker
     (`nix store diff-closures`): the first three run one-way DB migrations and need a dump and a
     person first, a docker daemon restart restarts every container. It sends a push and
     remembers the path, so it does not repeat itself. The compose stacks under `/volume2/docker`
     are not part of the system closure, so no deploy changes their images;
   - `dry-activate` (the default): runs `switch-to-configuration dry-activate` and reports once per
     release;
   - `switch`: sets the system profile, switches, waits for queued jobs, and rolls back to the
     running generation (`--set` to it, not "previous generation") if `switch-to-configuration`
     failed (it exits non-zero when a unit fails to start), sshd is down or lan0 has no address.
     A push either way, and a reminder when the kernel changed (a switch does not reboot).

`fh apply nixos` does the same resolve/realise/profile/switch in one command; the script uses
`fh resolve` instead so it can check the exact path it is about to activate and roll back.

### Trust

Whoever can push to `nas-deploy`, change the workflow, publish to the FlakeHub org or change one of
the actions the workflow uses can make the NAS activate a system as root. The actions are pinned to
commits and there is no `pull_request` trigger (fork PRs get neither OIDC nor the deploy key).
Protect `nas-deploy` on GitHub (owner only). Substitution checks the cache's signatures, so the
closure is what CI built.

### Rollout

1. Burn-in finalized (`nas-cutover-first-boot --finalize`).
2. NAS logged in to FlakeHub, CI green, a first release published from `nas-deploy`. Check with a
   test publish that flakehub-push accepts `rolling: true` from a branch other than the default
   one (unverified), and how long `include-output-paths` takes: it evaluates every output of the
   flake (surface, navi, the installer images), so a broken unrelated output blocks NAS releases.
   If either is a problem, publish tags (`v0.1.N`) or a sub-flake (`directory:`) with only
   `nixosConfigurations.nas`.
3. `nas.autoDeploy.enable = true;` (still `dry-activate`). Watch a few runs:
   `journalctl -u nas-auto-deploy`.
4. `nas.autoDeploy.action = "switch";`

### Limits

- No magic rollback: the health check runs on the box itself, so nothing outside confirms
  reachability. A generation that does not boot is caught by systemd-boot's boot counting
  (`base.nix`).
- Kernel and initrd changes take effect only at the next reboot, which stays manual.
- The stateful-package list matches closure names as `nix store diff-closures` prints them; a
  service that moves to a differently named package has to be added to `statefulPackages`.
