# atlas vault continuous sync (obsidian-headless). Run by the atlas-sync.service user unit.
# Requires a prior `ob login` + `ob sync-setup` (interactive, one-time).
#
# NixOS port of ../ugos-original/user-units/run.sh (was ~/.obsidian-sync/run.sh), packaged by
# ../user-services.nix. Node now comes from Nix (nodejs_22 in the packaging's runtimeInputs; the old
# ~/.nix-profile one died with the old /nix), `ob` itself stays an npm global in ~/.npm-global and
# finds `node` through its `#!/usr/bin/env node` shebang.
export PATH="$HOME/.npm-global/bin:$PATH"
exec ob sync --path "$HOME/atlas" --continuous
