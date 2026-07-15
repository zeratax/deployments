# home/ — home-manager targets

The actual home-manager configs are **not** here — they live in the standalone
[`dotfiles`](https://github.com/zeratax/dotfiles) repo (also used on WSL@work), pulled in
as the `dotfiles` flake input. This flake just re-exports them (`homeConfigurations`) and
wires **deploy-rs** `profiles.home` nodes to them (see `flake.nix`).

Existing dotfiles configs: `jonaa@surface`, `jonaa@kaine`, `jabdinghoff@LT-JABDINGHOFF`,
`jabdinghoff@sf-jabdinghoff`.

Deploy kaine's home-manager: `nix run github:serokell/deploy-rs -- .#kaine`.
Add `jonaa@navi` in dotfiles once navi exists.
