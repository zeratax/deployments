# NAS: FlakeHub Cache, CI and pull deploys

Merging a PR to `main` decides **what** goes live on the NAS. A **lane** decides only **when**.

## How a change goes live

1. A PR is merged to `main`. Merging is the approval; there is no separate deploy step.
2. CI (`.github/workflows/nas.yml`) builds `nixosConfigurations.nas`, pushes the closure to FlakeHub
   Cache, and publishes a private FlakeHub release `zeratax/deployments/0.1.<commit count>` with
   `include-output-paths: true`, so FlakeHub knows the store path of each output. It publishes only
   after the build succeeded.
3. The request workflow (`.github/workflows/deploy-request.yml`), on the same push, creates a GitHub
   deployment for the environment `nas`: ref = the pushed commit, payload `{"lane": …, "prs":
   [<number>]}` (`[]` for an admin's direct push without a PR).
4. On the NAS, `nas-auto-deploy.timer` (every 2 min) runs `nas-auto-deploy`. It applies the newest
   release once one of the requests it covers is due by its lane, and reports every step back to
   GitHub as a deployment status.

## App bumps

archive-browser is a flake input of this repository, so an app change used to need two merges: the app
PR, then a bump of `flake.lock` here. `.github/workflows/app-bump.yml` does the second one itself.
Every 10 minutes (or by hand: Actions → App bump → Run workflow, with "dry run" to only check and
build) it takes the newest commit of the app's `main` and bumps to it if:

1. the app's CI on that commit is green (while it runs, the bump waits; a red one is skipped);
2. every new commit on the app's `main` since the locked one came from a PR that an admin of the app
   merged, or whose merged commit one approved: with auto-merge GitHub names the agent that turned it
   on as the merger (first-parent history, so merge, squash and rebase merges all count);
3. `nix flake update <input>` changes nothing in `flake.lock` but that input's own entries (the graphs
   are compared from the root, so renumbered node names don't matter);
4. the NAS builds with it (the closure goes to FlakeHub Cache, so the publish on `main` only
   downloads it).

Then it pushes `bump/<input>`, opens or updates that PR and merges it. The bump takes the lane of the
upstream PRs, by the same label rules as here (below): `asap` by default, `window` if one of them is
labelled `deploy:window`, `now` if an admin of the app labelled one `deploy:now`. It carries that label,
which deploy-request trusts from this App. If check 2 fails, the PR stays open for a review instead. Its
text names the upstream PRs by number only: this repository is public, archive-browser is private. A
bump PR that `main` has overtaken (someone pushed the bump by hand) is closed by the next run.

## Lanes

| Lane | Waits for | How to ask |
|---|---|---|
| `asap` | the in-use checks of what this release interrupts, and no hard lock | the default for every merge |
| `window` | every in-use check below idle for 30 min, and no hard lock | label `deploy:window` on the PR when it is merged (anyone, agents included), or comment `/deploy window` on the merged PR. For big changes: many restarts, Roam itself, migrations |
| `now` | only hard locks | label `deploy:now` on the PR when it is merged, or comment `/deploy now` on the merged PR |

- `deploy:now`, `deploy:asap` and the comments count only when a repository admin made them (the
  workflow asks GitHub for the actor's permission; for a label it checks whoever added it last), or the
  app-bump App labelled its own bump (see App bumps). `deploy:window` counts from anyone: it only
  delays. `deploy:asap` overrides a `deploy:window` on the same PR. Agents add `deploy:window`
  themselves where it fits and write "Suggest now: <why>" in the PR description for the rest. A label
  added after the merge does nothing: comment instead.
- A release usually carries several merged PRs. It takes **now over window over asap** from the
  pending requests it covers: a big change merged for the window holds every release that contains it
  until then, so a later small merge doesn't drag it live; `/deploy now` overrides that.
- **The lane changes when, never what.** Every lane applies only the CI-built release of `main`, and
  every check below except the waits applies to all of them.

## What the deployer does on each run

1. **Requests.** `GET /repos/zeratax/deployments/deployments?environment=nas` with `If-None-Match`:
   an unchanged list answers `304`, which costs nothing against the rate limit. A request is pending
   until it has a final status; only requests created by `github-actions[bot]` (the workflow) in the
   last 14 days count. No pending request: done.
2. **Hard locks** hold every lane, `now` included: a backup, offsite copy or scrub (`busyUnits`), or
   another deploy (`/run/nas-auto-deploy.lock`; a manual deploy can take it too:
   `flock /run/nas-auto-deploy.lock …`).
3. **The release.** `fh list releases` gives the newest release and its commit; `fh resolve
   zeratax/deployments/=<version>#nixosConfigurations.nas` its store path. A request whose commit the
   release contains (GitHub's compare API) is covered by it. A newer commit waits for its release; a
   commit that is not on `main` fails.
4. **Already running:** covered requests succeed ("running 0.1.N").
5. **A hand deploy holds every lane.** If the running system is none of the newest 20 releases, a
   switch would drop it, so every covered request waits ("hand deploy (gen 55) is running, no
   release; main would drop it"), and one push says so. It stays on hold until a release is that
   system (merge it) or an admin comments `/deploy now` after it was activated.
6. **Substitute only** (`max-jobs 0`): nothing is built or evaluated on the NAS.
7. **Refuses** a release that changes a package in `statefulPackages` (from `nix store diff-closures`):
   for apps whose database migrates one way with nothing dumping it first. None today. Immich,
   Jellyfin and Paperless dump their database before a new version starts. A PostgreSQL major already fails the build. It
   stays refused until a newer release comes along. The compose stacks under `/volume2/docker` are not part of the
   system closure, so no deploy changes their images.
8. **What it interrupts:** `switch-to-configuration dry-activate` lists the units a switch would
   restart or stop.
9. **The lane** (in-use checks below).
10. `dry-activate` (the default): the covered requests get the status `inactive`, "dry run: would
    switch to 0.1.N now (asap); interrupts pi-roam.service …", and one push per release.
    `switch`: sets the system profile, switches, waits for queued jobs, and rolls back to the running
    generation (`--set` to it, not "previous generation") if `switch-to-configuration` failed (it
    exits non-zero when a unit fails to start), sshd is down or `lan0` (`healthInterface`) has no
    IPv4 address. One exception: a release that changes Immich, Jellyfin or Paperless (`migratingPackages`)
    stays when only a unit failed, because the old version can't read a migrated database; the push
    names the failed units. A push either
    way, and a reminder when the kernel changed (a switch does not reboot).

`fh apply nixos` does resolve, realise, profile and switch in one command; the deployer runs the steps
itself so it can check the exact path it is about to activate and roll back.

It also writes down what runs, for the dashboard: `/var/lib/nas-auto-deploy/running.json` holds the
running system, its release, commit and jj change ID (and those of the merged PR's last commit), or no
release for a hand deploy. The commit is not in the system itself (`system.configurationRevision`): then
every commit would be a new system, and merging a hand deploy would never end its hold (step 5).

### In-use checks

| Check | In use when | Interrupted by a restart or stop of | Lanes |
|---|---|---|---|
| a Roam agent run | a row of `"pi.sessions.store:pi.sessions.conversations"` in Roam's `store.sqlite` (read with `sqlite3 -readonly`) whose `run` is not `{"kind":"idle"}` | `pi-roam.service` | window, asap |
| VM `<name>` in use | `microvm@<name>` runs and the last report of its `roam-idle` (`roam/vm.nix`, in the unit's journal) is a "busy:" line, or there is none yet; idle after 5 quiet minutes | `microvm@`, `microvm-virtiofsd@`, `microvm-tap-interfaces@`, `microvm-macvtap-interfaces@`, `microvm-pci-devices@<name>`, `<name>-ssh.service` | window, asap |
| archive-browser's nightly jobs | `archive-enrich` (stopped after 95 min), `archive-watch` or `archive-embed` (no time limit) runs | `archive-browser.service` and those three | window, asap |
| someone watching on Jellyfin | `/Sessions` lists a session that plays something | `jellyfin.service` | window, asap |
| an interactive SSH login | a user session on a pseudo-terminal that logind does not count as idle (input within 30 min) | (any) | window only |

A check that fails (an unreadable store, say) counts as in use: the deploy waits and says so. Docker
needs no check: a switch doesn't restart its daemon (`docker.nix`). Everything else restarts freely. More checks: `nas.autoDeploy.inUse.<name> = { description; units; windowOnly;
command; }` (`command` exits 0 when idle, 1 when in use).

`asap` waits only for checks whose units the release restarts or stops. If it waits longer than 30
min, one push says for what and links the PRs; `/deploy now` there goes ahead.

### Statuses

What GitHub shows with each deployment request:

| State | Description |
|---|---|
| `queued` | "waiting for: …": a hard lock, the release of a newer commit, a hand deploy, the closure in the cache, what is in use, or the window |
| `in_progress` | "switching to 0.1.N (lane)" |
| `success` | "switched to 0.1.N (lane)", or "running 0.1.N" when the system already had it |
| `failure` | "rolled back: …", "0.1.N needs a person (dump first): immich", or "… is not on main" |
| `inactive` | "dry run: would switch to 0.1.N now (lane); interrupts …" (`action = "dry-activate"`) |

A status is posted only when it changes. A push to `main` without a PR creates no request; it goes live
with the next one.

## Pieces

| Piece | Where | State |
|---|---|---|
| Determinate Nix, FlakeHub Cache as a substituter | `default.nix` imports `inputs.determinate.nixosModules.default` | in the config; needs a login on the box |
| CI build of `nixosConfigurations.nas`, pushed to FlakeHub Cache | `.github/workflows/nas.yml`, job `build` | runs on pushes to `main` |
| Private FlakeHub release with resolved store paths | same workflow, job `publish` | every push to `main`, after `build` passed |
| Deployment requests with a lane | `.github/workflows/deploy-request.yml`, calling `deploy-request-reusable.yml` | on pushes to `main` (reading the merged PR's lane label: `deploy:window`, `deploy:now`, `deploy:asap`; default `asap`) and `/deploy` comments |
| Deployer | `auto-deploy.nix` + `auto-deploy.sh`, `nas.autoDeploy`; token: `auto-deploy-github.nix` | on, `action = "switch"` |
| App bumps | `.github/workflows/app-bump.yml` + `.github/scripts/app-bump.sh`, the GitHub App "ZX Auto Bump" | every 10 min while the repository variable `APP_BUMP` is `on` (unset it to pause bumps); needs the App |
| VM test | `tests/auto-deploy.nix` (`checks.x86_64-linux.auto-deploy`) | lanes, holds, statuses and real switches against stand-ins for GitHub and FlakeHub |

The request workflow is written to move to a shared repository as a reusable workflow; every repo
with a deploy target then calls it with its targets.

## One-time setup

1. **Log the NAS in to FlakeHub** (as root, by a person; the token never goes into this repo):

   ```bash
   sudo determinate-nixd login
   ```

   Check: `nix config show | grep substituters` lists `https://cache.flakehub.com/`, and
   `/nix/var/determinate/netrc` exists. Device tokens last at most 90 days
   (`determinate-nixd auth token device list`), so the login has to be repeated; the deploy unit
   says so in a push when `fh` fails.
2. **Private input:** CI fetches `archive-browser` (private, `git+ssh`). Create a read-only deploy key
   on that repository and store its private half as the Actions secret `ARCHIVE_BROWSER_DEPLOY_KEY`
   of this repository.
3. **FlakeHub org:** the FlakeHub GitHub app must be installed for the owner, on a plan with
   FlakeHub Cache and private flakes.
4. **GitHub token for the NAS:** a GitHub App with the repository permission `deployments: write`
   (nothing else), installed on this repository. A timer on the NAS mints installation tokens from
   its key (1 h each) into a file; `nas.autoDeploy.github.tokenFile` names that file, which the
   deployer reads on every run. No person's token.
5. **App bumps:** a second GitHub App, "ZX Auto Bump", with Contents: write, Pull requests: write and
   Checks: read, installed on this repository and archive-browser. Its client ID goes into the
   repository variable `BUMP_APP_CLIENT_ID`, its key into the secret `BUMP_APP_KEY` of the environment
   `app-bump` (deployment branches: `main` only), and the App becomes a bypass actor of the main
   ruleset, mode "pull requests". A dry run by hand first, then the repository variable
   `APP_BUMP=on` starts the schedule. Not the deployer's App: that one's key sits on the NAS and may only
   post deployment statuses.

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

A switch by hand is a hand deploy: automatic deploys hold until a release is exactly that system.
Merge what you deployed, or comment `/deploy now` to have the next release replace it.

## Trust

Whoever can merge to `main`, change the workflows, publish to the FlakeHub org or change one of the
actions `nas.yml` uses can make the NAS activate a system as root. `main` is already protected: the
ruleset "default branch: PR + approval" requires a pull request with an approval and blocks force pushes
and deletion (repository admins can bypass it). The actions are pinned to commits,
the request workflow uses none, and there is no `pull_request` or `pull_request_target` trigger: fork
PRs get neither OIDC nor the deploy key. The request workflow runs on pushes to `main` and on comments
(the default branch's workflow file) and never checks out PR code. (`pull_request_target` would not
even start: GitHub blocks it on public repositories by default.) Substitution checks the cache's signatures, so the closure is what CI built.

A deployment request changes only the timing. A forged request can make a release that is already on
`main` go live sooner: with `now` it skips the in-use checks and replaces a hand deploy, but it never
passes a hard lock or a refused release. The deployer counts only requests created by
`github-actions[bot]` (`nas.autoDeploy.github.creators`), and the workflow counts `now` and `asap`
only from repository admins and the app-bump App. `window` counts from anyone who can label a PR:
the worst it does is make a release wait for a quiet NAS.

The app-bump App can merge into `main` without a review: it is a bypass actor of the ruleset, for pull
requests only. So whoever holds its key can deploy any change. The key is a secret of the environment
`app-bump`, which only `main` may use, so only workflow code that already passed review on `main` sees
it. The workflow merges only its own bump of an app input, and only when every new commit on the app's
main came from a PR an admin of the app merged (otherwise the bump waits for a review). That moves the
app's trust into this repository: merging to archive-browser's `main` now deploys to the NAS, module
and units included, so that repository must stay as locked down as this one (PR, approval, no other
accounts with access, Actions may not approve).

## Rollout

Steps 1–3 are done (2026-12-26). Step 4 is the pull request that sets `action = "switch"`. Until a host
runs that, its deployer stays a dry run, so it cannot switch itself to it: that one switch is by hand.

1. Burn-in finalized (`nas-cutover-first-boot --finalize`).
2. This setup merged to `main` by a pull request, CI green, a first release published from `main`.
   Check:
   - that `fh resolve zeratax/deployments/=0.1.N#nixosConfigurations.nas` resolves that exact
     release (FlakeHub's exact-version requirement; unverified);
   - how long `include-output-paths` takes: it evaluates every output of the flake (surface, navi,
     the installer images), so a broken unrelated output blocks NAS releases. If that is a problem,
     publish a sub-flake (`directory:`) with only `nixosConfigurations.nas`. The VM tests are kept out of
     it (`flake.nix`): with them it needed 18 GB, and the CI machine (16 GB) was shut down mid-publish.
3. The GitHub App and its token file on the NAS, then `nas.autoDeploy.enable = true;` (still
   `dry-activate`). Merge a few PRs and watch: the deployment statuses ("waiting for: …", "dry run:
   would switch …"), whether GitHub shows them on the PR pages (the requests are for the merge
   commit, not the PR's head; unverified), and `journalctl -u nas-auto-deploy`.
4. `nas.autoDeploy.action = "switch";`

## Limits

- No magic rollback: the health check runs on the box itself, so nothing outside confirms
  reachability. A generation that does not boot is caught by systemd-boot's boot counting
  (`base.nix`).
- Kernel and initrd changes take effect only at the next reboot, which stays manual.
- The stateful-package list matches closure names as `nix store diff-closures` prints them; a
  service that moves to a differently named package has to be added to `statefulPackages`.
- The Roam check knows Roam's table name, the VM check `roam-idle`'s log lines. If either changes,
  the check counts as in use and `asap` deploys that interrupt Roam or the VM wait until the VM
  stops or `/deploy now`.
- With archive-browser's nightly jobs running, a switch that does not restart them still waits up to
  2 min for their start jobs before the health check.
