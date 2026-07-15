# deployments — personal infrastructure

Declarative NixOS + home-manager for my personal machines, deployed with
**[deploy-rs](https://github.com/serokell/deploy-rs)** (magic rollback).

Replaces the old nixops/Hetzner setup — that lives on the **`nixops`** branch
now (history only, not maintained).

## Layout

```
hosts/     NixOS systems         → deploy-rs profiles.system
  navi/      old ThinkPad → NixOS 26.05 rebuild (WIP, see hosts/navi/README.md)
  surface/   TODO: fold in ~/git/nixos-config
home/      home-manager targets  → deploy-rs profiles.home
           (actual HM configs live in the standalone `dotfiles` repo, pulled in
            as a flake input — see home/README.md)
nas/       TODO (deferred): UGREEN NAS docker stacks (Firefly/Ghostfolio/importer)
```

## Deploy

```sh
nix run github:serokell/deploy-rs -- .#kaine   # one node (kaine's home-manager)
nix run github:serokell/deploy-rs -- .         # all nodes
```

Home-manager on a fresh machine (no separate dotfiles clone needed):

```sh
home-manager switch --flake github:zeratax/deployments#jonaa@<host>
```

## TODO

- [ ] **navi**: on-device verification pass, then real config — TPM2-sealed LUKS auto-unlock,
      keep the existing encrypted btrfs, single `jonaa` user + dotfiles HM, auto nix-gc.
- [ ] **surface**: migrate `~/git/nixos-config` in here.
- [ ] **nas**: manage the docker stacks declaratively (compose + justfile, or arion).
- [ ] Push: set this branch as the remote default, keep `nixops` as archive.
