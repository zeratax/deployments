# deployments — deploy-rs recipes.  `just` to list.

default:
    @just --list

# Deploy all nodes
deploy *ARGS:
    nix run github:serokell/deploy-rs -- {{ARGS}} .

# Deploy one node, e.g. `just node kaine`
node NAME *ARGS:
    nix run github:serokell/deploy-rs -- {{ARGS}} .#{{NAME}}

# Deploy a node using your LOCAL (unpushed) dotfiles instead of the pinned input.
# Kills the "push then update-input" round-trip when iterating on home-manager.
deploy-local NAME *ARGS:
    nix run github:serokell/deploy-rs -- {{ARGS}} \
      --override-input dotfiles "path:{{justfile_directory()}}/../dotfiles" \
      .#{{NAME}}

# Bump the pinned dotfiles input to its latest commit
update-dotfiles:
    nix flake update dotfiles

# deploy-rs schema/health checks
check:
    nix flake check
