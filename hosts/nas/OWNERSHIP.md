# nas: who owns what after the UGOS cutover

Summary of the dry-run ownership inventory (step 05c, 2026-11-02) and the proposed list for
`nas.storage.normalizeOwnership.paths` (`storage.nix`). Aggregates only: no file names, directory
paths to depth 3 at most (depth 1 below `Archive` and `Media`). The counts are a snapshot of that
day; UGOS keeps writing as uid 0 until its last shutdown.

## How far the inventory reaches

- It lists every entry that is uid 0 **or** lacks u+rw for its owner (`find -uid 0 -o ! -perm -u+rw`,
  mode from `%m`: a setuid/setgid/sticky bit would show as a fourth digit, and none does). So the
  root-owned counts are complete, but an entry of any other owner appears only if it is read-only.
- Hence uids 999, 70, 2000, 2999 (container data) are **not visible**: no listed entry in any tree has
  an owner other than 0 or 1000 (one `0:1000` file in the docker tree). `users.nix` still needs
  `find /volume2/docker -printf '%U:%G\n' | sort -u` for that.
- No device files, fifos, setuid/setgid/sticky entries. Sockets: 10, all in `jonaa/#recycle`.
- The inventory ran without `-xdev`; the unit uses `-xdev`. The live subvolumes are only the share
  roots and `@home/{jonaa,ingo}` (`05-subvolumes-pool1.txt`), so no proposed path contains a nested
  subvolume and `-xdev` skips nothing. Homes must be addressed as `/home/<user>`: `/volume1/@*` is
  asserted off-limits.
- `normalizeOwnership` is a **chown only**: it touches entries that are `0:0` and never changes a mode.

## Result in short

- Proposed list: **13 paths = 67,451 root-owned entries, plus the optional `Media/Anime` (+22,418).**
  Seven of the paths (the `#recycle` roots, 10,192 entries) are a hard prerequisite: Samba's
  recycle guard (`samba.nix`) refuses every connection to Archive, Paperless, Games, Projects,
  Resources and to both home shares while their `#recycle` is `0:0 777`.
- `~/projects`, `~/documents` and `~/.config/systemd` (the user-unit tree) are `0:0 700` on disk, so
  jonaa cannot even enter them after the cutover. The five home paths in the list hold 57,244
  root-owned entries.
- Five things a chown cannot fix, none handled anywhere in the repo (section "Not fixable by chown"):
  nine `Media/<library>` directories are `1000:10` mode **000**; 16,718 root-owned entries under
  `~/projects` are mode 000/111 and stay unreadable after the chown; 2 project dirs are mode 0200;
  `Archive/personal-media` (34,720 entries) is entirely read-only; 10 read-only dirs in `Archive/#recycle`.
- Root on purpose, left alone: `Media/Photos` (Immich, 217,612), `Paperless/{media,export}` (669),
  `/volume2/docker` (123,889 listed, 98% Jellyfin), and the Jellyfin-written sidecars inside the video
  libraries (75,862 of 75,975 root-owned entries there, see below).

## Proposed list

```nix
nas.storage.normalizeOwnership = {
  paths = [
    # --- Required: nas-smb-guard refuses a share whose #recycle is not owned by the effective
    # --- user (jonaa for the shares, %u for personal_folder). 10,192 entries.
    "/volume1/Archive/#recycle" # 103
    "/volume1/Paperless/#recycle" # 19
    "/volume1/Resources/#recycle" # 7
    "/volume1/Projects/#recycle" # 2
    "/volume1/Games/#recycle" # 2
    "/home/jonaa/#recycle" # 10,057 (554 dirs 777, 9,493 files mostly 600, 10 sockets)
    {
      path = "/home/ingo/#recycle"; # 2
      owner = 1001;
      group = 100; # ingo:users; only the bin is root-owned, the rest of his home is not
    }

    # --- jonaa's data, root-owned because UGOS's Samba wrote as uid 0 (57,259 entries)
    "/home/jonaa/projects" # 50,070: 0700/0600 SMB-style trees, a 14k pnpm store, node_modules
    "/home/jonaa/documents" # 7,159: 100% 0700/0600
    "/home/jonaa/.config" # 9: user-unit tree (0:0 700), opforjellyfin config
    "/home/jonaa/scripts" # 3
    "/home/jonaa/firefly" # 3: 755 dirs, probably bind-mount sources docker created as root
    "/volume2/Unsorted" # 15: 12 loose files, 1 subdir (+1 file in it), the share root

    # --- Optional (22,418). 26 root-owned series directories and 46 root-owned video files sit
    # --- here; Sonarr (uid 1000) and jonaa over SMB cannot add to those series directories.
    # --- 22,344 of the entries are Jellyfin sidecars and come along for free.
    "/volume1/Media/Anime"
  ];

  # Unchanged defaults, written out. A path may contain an exclude (it is pruned); it may not be
  # inside one (assertion), and /volume2/docker and /volume{1,2}/@* are asserted off-limits.
  exclude = [
    "/volume1/Paperless/media" # 668: paperless-ngx runs as root until Stage B (then 1002)
    "/volume1/Paperless/export" # 1: exporter output, root container
    "/volume1/Media/Photos" # 217,612: Immich library, root container (74% of all root-owned in Media)
  ];
};
```

Alternative with the same effect today: replace the six `/home/jonaa/...` lines by `"/home/jonaa"`
(the same 67,301 entries; the whole-`@home` inventory walk took 129 s). It also covers root-owned
things that appear in the home before the cutover, which the narrow list does not.

Cost: the unit chowns 67,451 entries (89,869 with `Media/Anime`), after one walk per path. Walk times
are only known for whole trees, from the inventory: `@home` 129 s, `Media` 258 s (including Photos,
which the unit prunes), `Archive` 268 s (not walked by this list, only its bin), the rest at most 5 s.
It writes a record of every changed path to `/volume2/nixos-migration/ownership-before-*.txt`
(~90k lines, full paths: **keep these out of git**).

## Not in the list, on purpose

| path | root-owned entries | reason |
|---|---|---|
| `/volume1/Paperless/media`, `/export` | 668, 1 | Paperless runs as root (README); Stage B moves it to uid 1002, which needs its own chown then. Default excludes |
| `/volume1/Media/Photos` | 217,612 | Immich, root container; default exclude. (Its own directory is `1000:10` mode 000, see "Not fixable by chown") |
| `/volume2/docker` | 123,849 (+1 `0:1000`, 39 `1000:10`) | container data, asserted off-limits. Jellyfin 121,764 (config 114,031, cache 7,733), restic 1,488, crowdsec 247, wyoming-* 206, paperless 72, arr-stack 26, tailscale 16, traefik 8, ollama-embed 19. Holds the keys that must stay root (traefik ACME store, tailscale state/certs, ollama key, restic). Never widen a path to `/volume2` |
| `/volume1/@*`, `/volume2/@*` | n/a | UGOS snapshots, `@docker`, `@btrbk`; asserted off-limits |
| `Media/{Shows,Sendungen,Movies,Filme,Anime Movies,Music}` | 23,647, 21,678, 5,736, 1,732, 752, 12 | Jellyfin sidecars (below); new ones keep arriving as root, so a chown only clears the backlog. Real root-owned user data across the six: 14 videos (all in `Shows`) and 25 other files |
| `Media/encodes` | 30 | outputs of ffmpeg that `media-encoder` (a jonaa user unit) execs inside the root Jellyfin container: they are root-written by design |
| `Media/.recycle` | 5 | leftover; the Media share has no recycle VFS |
| `Paperless/consume` | 1 | stays root's: Paperless (root, `USERMAP_UID=0`) chowns it to 0:0 at every start. SMB and the scanner write through a POSIX ACL (`g:admin:rwx`, default too) that the installer's 04 sets, recording the old ACL for the rollback |
| share roots (7), `/home/jonaa`, `/home/ingo` | 1 (Unsorted's root) | tmpfiles rules `50-nas-roots`. The six pool1 share roots are absent from the lists only because dry-run step 05 had already handed them to `1000:10 0770` on the overlay; `05c-key-paths.txt` has their raw state, `0:0 770` |
| bodies of Archive, Games, Projects, Resources | 0 | nothing root-owned outside `#recycle` |
| body of `/home/ingo` | 0 | only his `#recycle` is root-owned (he is not in `@admin`, so never wrote as uid 0) |

Root-owned entries in the video libraries (all libraries except Photos, `.recycle`, `encodes`:
75,975), classified by name pattern: 20,604 Jellyfin trickplay directories (`*.trickplay` and their
resolution subdirectory), 29,604 trickplay tiles, 14,356 artwork images, 11,298 `.nfo`/`.xml`: together
**75,862 (99.85%)**. What is left: 26 series directories (all in `Anime`), 60 video files (46 in
`Anime`, 14 in `Shows`), 27 other files. These sidecars come from the Jellyfin container, which
evidently runs as root (its whole 121,764-entry config/cache tree is `0:0`), so they keep appearing as
root. The practical damage is that a non-root recursive delete of a series folder (Sonarr, or jonaa
over SMB) fails on the root-owned trickplay directories. The permanent fix is Jellyfin as `1000:10`, or
keeping trickplay/artwork out of the media folders; both are Stage B decisions, not part of this list.

## Inventory by tree

Modes: 600/700 = owner-only, the look of an SMB write as uid 0 on this box; 644/755 = created by a root
process; 777/766 = recycle bins; `0` = mode 000; 444/555 = read-only. Counts are entries (dirs, files,
links+sockets); the mode column is `mode×count`.

| tree | listed | `0:0` | other owner (read-only) | inventory walk | verdict |
|---|---:|---:|---:|---:|---|
| `@home` | 72,988 | 67,304 | 5,684 | 129 s | six subtrees + two bins |
| `Media` | 293,631 | 293,622 | 9 | 258 s | Photos excluded, sidecars, 9 mode-000 dirs |
| `Archive` | 35,569 | 103 | 35,466 | 268 s | bin only; the rest is read-only |
| `Paperless` | 689 | 689 | 0 | 1 s | bin only (669 are app-managed) |
| `Projects` | 2 | 2 | 0 | 5 s | bin only |
| `Resources` | 7 | 7 | 0 | 4 s | bin only |
| `Games` | 2 | 2 | 0 | 5 s | bin only |
| `Unsorted` | 15 | 15 | 0 | 0 s | whole tree |
| `docker` | 123,889 | 123,849 | 40 (39 `1000:10`, 1 `0:1000`) | 5 s | untouched |

### `@home` (root `/volume1/@home`)

| subtree | uid:gid | dirs | files | links/socks | modes | total |
|---|---|---:|---:|---:|---|---:|
| `(tree root)` = `/home` | 0:0 | 1 | - | - | 755×1 | 1 |
| `jonaa/projects` (the dir itself) | 0:0 | 1 | - | - | 700×1 | 1 |
| `jonaa/projects/(loose files)` | 0:0 | - | 1 | - | 600×1 | 1 |
| `jonaa/projects/agent-bridge` | 0:0 | 1,987 | 18,313 | 420 | **0×16,654**, 755×2,031, 600×754, 444×651, 777×420, 644×209, 111×1 | 20,720 |
| `jonaa/projects/.pnpm-store` | 0:0 | 260 | 14,027 | 1 | 644×14,008, 755×279, 777×1 | 14,288 |
| `jonaa/projects/of-dl` | 0:0 | 282 | 6,611 | - | 600×4,859, 644×1,752, 700×202, **0×63**, 755×17 | 6,893 |
| `jonaa/projects/bookmark_reddit_lookup` | 0:0 | 14 | 5,208 | - | 600×5,208, 700×14 | 5,222 |
| `jonaa/projects/pf` | 0:0 | 153 | 2,149 | 4 | 600×2,149, 700×153, 777×4 | 2,306 |
| `jonaa/projects/fansly-downloader-ng` | 0:0 | 96 | 283 | 1 | 600×283, 700×96, 777×1 | 380 |
| `jonaa/projects/agent-bridge-new`, `-subagent-fix` | 0:0 | 15+15 | 82+82 | 1+0 | 644×106, 755×84, 600×4, 777×1 | 195 |
| `jonaa/projects/patreon-dl`, `airtable`, `artemismoon-search`, `archive-scripts` | 0:0 | 18 | 46 | - | 600×46, 700×18 | 64 |
| `jonaa/projects` read-only entries (13 projects) | 1000:10 | 2 | 4,852 | - | 444×4,843, 555×9, **200×2** | 4,854 |
| `jonaa/documents` | 0:0 | 1,823 | 5,336 | - | 600×5,336, 700×1,823 | 7,159 |
| `jonaa/#recycle` | 0:0 | 554 | 9,493 | 10 | 600×7,739, 444×1,312, 777×554, 700×362, 644×79, 755×11 | 10,057 |
| `jonaa/.config` | 0:0 | 5 | 1 | 3 | 700×5, 777×3, 600×1 | 9 |
| `jonaa/.cache` | 1000:10 | - | 830 | - | 444×830 | 830 |
| `jonaa/scripts` | 0:0 | 1 | 2 | - | 600×2, 700×1 | 3 |
| `jonaa/firefly` | 0:0 | 3 | - | - | 755×3 | 3 |
| `ingo/#recycle` | 0:0 | 1 | 1 | - | 777×1, 755×1 | 2 |

Remarks: `jonaa/projects` holds 50,070 root-owned entries in 13 places; 9 further projects have no
root-owned entry at all (4,141 read-only entries). The 5,684 read-only entries of `@home` are
2,701 files in `.git/objects`, 2,142 more git object/pack files (2 unclassified), 830 in `~/.cache`,
9 packs at 555 and the two mode-0200 directories: nothing to do except those two. Root-owned
secret-looking names: 402 files in `projects` (380 of them in `agent-bridge`'s `node_modules`, 3
`.env` files, 1 key/cert file), 12 in `documents`, 3 in `#recycle`. No root-owned `.ssh`. `pf` is the
only project with root-owned entries that a user unit (`kmm-download`, runs as jonaa) works in. Key
paths (`05c-key-paths.txt`): `jonaa/projects`, `jonaa/documents` and the user-unit dir below
`jonaa/.config/systemd` are `0:0 700`; `.ssh` is `1000:10 700`; `jonaa` itself is `1000:10 770`
(tmpfiles makes it 0700); `ingo` is `1001:10 770`.

### `Media` (library level only)

| library | uid:gid | dirs | files | modes | total |
|---|---|---:|---:|---|---:|
| `Photos` | 0:0 | 85,553 | 132,059 | 644×132,059, 755×85,553 | 217,612 |
| `Photos` (the dir itself) | 1000:10 | 1 | - | **0×1** | 1 |
| `Shows` | 0:0 | 6,762 | 16,885 | 644×16,885, 755×6,762 | 23,647 |
| `Anime` | 0:0 | 7,206 | 15,212 | 644×15,212, 755×7,206 | 22,418 |
| `Sendungen` | 0:0 | 5,494 | 16,184 | 644×16,184, 755×5,494 | 21,678 |
| `Movies` | 0:0 | 812 | 4,924 | 644×4,924, 755×812 | 5,736 |
| `Filme` | 0:0 | 242 | 1,490 | 644×1,490, 755×242 | 1,732 |
| `Anime Movies` | 0:0 | 114 | 638 | 644×638, 755×114 | 752 |
| `encodes` | 0:0 | - | 30 | 644×30 | 30 |
| `Music` | 0:0 | - | 12 | 644×12 | 12 |
| `.recycle` | 0:0 | - | 5 | 644×5 | 5 |
| `Anime`, `Books`, `Filme`, `Movies`, `Music`, `Sendungen`, `Shows`, `unsorted` (the dirs themselves) | 1000:10 | 8 | - | **0×8** | 8 |

### `Archive`, `Paperless`, `Projects`, `Resources`, `Games`, `Unsorted`

| subtree | uid:gid | dirs | files | modes | total |
|---|---|---:|---:|---|---:|
| `Archive/personal-media` | 1000:10 | 558 | 34,162 | 555×34,154, 444×566 | 34,720 |
| `Archive/#recycle` | 0:0 | 16 | 87 | 777×94, 555×6, 766×1, 755×1, 644×1 | 103 |
| `Archive/#recycle` | 1000:10 | 10 | 736 | 555×746 | 746 |
| `Paperless/media` | 0:0 | 187 | 481 | 644×471, 755×187, 766×10 | 668 |
| `Paperless/#recycle` | 0:0 | 11 | 8 | 777×11, 644×5, 766×2, 755×1 | 19 |
| `Paperless/consume`, `Paperless/export` | 0:0 | 2 | - | 755×2 | 2 |
| `Projects/#recycle`, `Games/#recycle` | 0:0 | 1+1 | 1+1 | 777×2, 755×2 | 4 |
| `Resources/#recycle` | 0:0 | 5 | 2 | 777×5, 766×1, 755×1 | 7 |
| `Unsorted` (12 loose files) | 0:0 | - | 12 | 644×10, 766×2 | 12 |
| `Unsorted` (1 subdir) | 0:0 | 1 | 1 | 777×1, 766×1 | 2 |
| `Unsorted` (share root) | 0:0 | 1 | - | 770×1 | 1 |

`Archive` contains nothing root-owned outside `#recycle`.

### `docker` (depth 1, for the record; never chowned)

| stack | uid:gid | total | note |
|---|---|---:|---|
| `jellyfin` | 0:0 | 121,764 | root container; config 114,031, cache 7,733 |
| `restic` | 0:0 | 1,488 | root-only backup scripts/cache |
| `crowdsec` | 0:0, 0:1000 | 246, 1 | 81 symlinks; the `0:1000` entry is one 640 file |
| `wyoming-canary`, `-qwen3-asr`, `-onnx-asr` | 0:0 | 85, 70, 51 | model caches, HF lock files (664/666) |
| `paperless`, `ollama-embed`, `tailscale`, `traefik` | 0:0 | 72, 19, 16, 8 | keys: tailscale state/certs, traefik ACME store, ollama key (all 0600) |
| `arr-stack` | 0:0, 1000:10 | 26, 8 | root: gluetun's server cache (25) + one port-forwarding log; 1000:10: read-only qBittorrent search plugins and a git pack |
| `media-encoder`, `wyoming-kokoro-de` | 1000:10 | 28, 3 | read-only git objects/packs |
| `immich`, `jellystat`, `nas-watchdog`, 1 loose file | 0:0 | 4 | |

## Not fixable by chown

The unit never changes a mode. These need a decision or a separate step (they do not belong in
`normalizeOwnership`):

1. **`Media/<library>` directories are mode 000** (owner `1000:10`): `Anime`, `Books`, `Filme`, `Movies`,
   `Music`, `Sendungen`, `Shows`, `unsorted` (and `Photos`). The arr stack (uid 1000, `Media` is its
   `/data`) and SMB (forced jonaa:admin) cannot enter them; root containers (Jellyfin, Immich) can.
   Nothing in `storage.nix` covers them (`50-nas-roots` is the share roots only). Suggested: extend
   that tmpfiles set, so `nas-roots-volume1` applies it on every mount (same `z`, non-recursive):
   ```nix
   # storage.nix, next to shareRoots
   mediaLibraries = map (l: "/volume1/Media/${l}") [
     "Anime" "Books" "Filme" "Movies" "Music" "Sendungen" "Shows" "unsorted"
   ];
   # and in systemd.tmpfiles.settings.${rootsRules}, after the shareRoots genAttrs:
   #   // lib.genAttrs mediaLibraries (_: rootMode "0770" "jonaa" "admin")
   ```
   Not `Photos`: only Immich (root) needs it, and because Samba forces jonaa:admin for everyone, 0770
   would show the whole Immich library to every user of the share (ingo is valid through `@Family`).
   Same question for the other eight: 000 hides them from all SMB users, 0770 shows them to all.
   What UGOS's ACL granted per library is not recoverable here (`system.ugacl_self` reads as
   unsupported), so which of them ingo may see is for Jona to say.
2. **Mode-000 content under `~/projects`**: 16,654 files (+1 at 0111) in the `node_modules` of
   `agent-bridge` and 63 directories in `of-dl` (its downloaded-output area, already excluded from
   restic). Owner bits are 0, so after the chown jonaa still cannot read them. `node_modules` is regenerable
   (`rm -rf node_modules && pnpm install`); otherwise a one-off after the normalization:
   `find /home/jonaa/projects -xdev -perm 000 -exec chmod u+rwX {} +`.
3. **Two directories in `~/projects` are `1000:10` mode 0200** (not listable, not enterable): `chmod u+rwx`.
4. **`Archive/personal-media` is entirely read-only**, all `1000:10`: 558 dirs 555, 33,596 files 555,
   566 files 444. Nothing root-owned, so the chown is a no-op; but jonaa (forced user) cannot create,
   rename or delete inside those 558 directories over SMB. UGOS's ACL probably hid this. Looks like a
   deliberate archive lock; if Jona wants to keep curating it:
   `find /volume1/Archive/personal-media -xdev -type d -perm 555 -exec chmod u+w {} +`.
5. **Ten `555` directories inside `Archive/#recycle`** (jonaa-owned): a later delete that mirrors into
   one of them cannot be moved in and probably falls into vfs_recycle's "Move error, purging" path
   (permanent). `chmod u+w` on those ten.

## Risks

- **Root on purpose inside the proposed paths: nothing found.** The secret-looking root-owned files
  are jonaa's own (project `.env`, dependency files) and become jonaa-owned 0600, still private. The
  real root-by-design secrets are all under `/volume2/docker`, which the assertion keeps out. Do not
  turn `/volume2/Unsorted` into `/volume2`.
- **Symlinks:** 430 root-owned symlinks (427 in `projects`, 3 in `.config`: the `*.wants` links of
  the user units). The unit uses `find` without `-L` and `chown --no-dereference`, so only the link
  changes, never its target. Dangling ones (old Nix store) are fine.
- **Hard links:** the inventory has no link counts. chown acts on the inode, so a hard link between a
  chowned and an excluded tree would change both names. Hard links cannot cross btrfs subvolumes
  (`@home/jonaa`, each share), and inside `@home/jonaa` both ends are in the list (pnpm store and
  `node_modules`). If the arr stack hard-links downloads into the libraries, those files are
  jonaa-owned already (one inode, one owner), so no root-owned library file can share an inode with
  one of them.
- **Step-A containers:** the arr stack (`PUID 1000 / PGID 10`) only gains access. Root containers
  (Jellyfin, Immich, Paperless, gluetun, traefik, crowdsec, tailscale) bypass DAC and are unaffected;
  none of their data is chowned. No container in the README table that runs as a non-root uid other
  than 1000 binds any of the listed trees (binds there are `/volume2/docker/*`, `/volume1/Media`,
  `/volume1/Paperless/*`, `/home/jonaa/firefly`, `~/projects/agent-bridge`).
  `media-encoder` (jonaa user unit) keeps getting root-written files in `Media/encodes`; it can delete
  them but not rewrite one in place.
- **chown bumps ctime of 67k-90k inodes:** restic backs up `@home/jonaa` (without `node_modules`,
  `.cache`, `#recycle` and the downloaded output of `of-dl`), so the first nightly re-reads up to ~57k changed files once
  (dedup: almost no new data); `Media/Anime` is not in restic. `nas-recycle-cleanup` counts by ctime,
  so everything in the chowned bins gets a fresh 30 days: no change, the grace period starts at the
  cutover anyway. btrbk snapshots of `@home/jonaa`, `Archive`, `Paperless`, `Projects`, `Resources`,
  `Games` keep the old metadata: tens of MB of copy-on-write (estimate, not measured).
- **Run it once, late:** after UGOS's last shutdown (UGOS keeps creating uid 0 files until then),
  with no container running: the installer's step 04 runs it before the first NixOS boot. A tree
  with a record is not walked again: a second run applies the record again (which finishes a run
  that was cut short); delete the record to redo the walk. **Never on the live system after the
  cutover:** by then root containers have re-created root-owned files at recorded paths, and the
  re-applied records would hand those to jonaa. `nas-normalize-ownership.service` refuses once
  `/volume2/nixos-migration/cutover/04-done` exists. Anything created root-owned
  outside the listed paths after the dry run (a new top-level folder in the home, a new Media library)
  is not covered; re-run the inventory for those two trees right before the cutover.
- **Stage B:** Paperless to uid 1002 needs its own chown of `Paperless/media` (668 entries today) and
  `export`; Jellyfin as 1000:10 would need `/volume2/docker/jellyfin` (121,764), which the assertion
  forbids, so that one is a by-hand step at the time.
- **Not checked, cannot be from this data:** other-uid container data (see top), what the compose files
  bind-mount from `~`, the UGOS ACL contents, whether `Anime`'s 26 root-owned series are still airing.

## After the run

```sh
# every listed tree: expect 0 remaining root:root entries
for p in /home/jonaa/{projects,documents,.config,scripts,firefly,'#recycle'} /home/ingo/'#recycle' \
         /volume2/Unsorted /volume1/{Archive,Paperless,Resources,Projects,Games}/'#recycle'; do
  printf '%s: %s\n' "$p" "$(find "$p" -xdev -uid 0 -gid 0 | wc -l)"
done
journalctl -t nas-smb-guard -b | grep -c refused     # expect 0 after connecting to each share once
find /volume1/Media -maxdepth 1 -type d -perm 000     # the nine library dirs, until fixed
```

Method: `zstd -dc 05c/<pool>-<tree>.txt.zst | awk` over all nine lists (526,792 lines, matching the
`entries=` in each `.status`). Classes of the Media sidecars are by name pattern, not by looking
inside the files.
