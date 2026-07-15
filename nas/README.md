# nas/ — UGREEN NAS (deferred)

TODO. The NAS is **not NixOS** (UGREEN Linux + Docker), so it can't take a NixOS closure.
Plan: keep the docker-compose stacks here and deploy them over SSH.

Current stacks running on the NAS (`~/…` compose dirs), to bring under version control:
- **Firefly III** + FinTS importer + cron (`:8088` / `:8089`)
- **Ghostfolio** (`:3333`)

Options: a `justfile`/`Makefile` that `scp`s compose files + `docker compose up -d` over SSH,
or **[arion](https://github.com/hercules-ci/arion)** to define the compose stacks in Nix.
