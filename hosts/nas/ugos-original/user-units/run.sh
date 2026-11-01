#!/usr/bin/env bash
# atlas vault continuous sync (obsidian-headless). Run by the atlas-sync.service
# user unit. Requires a prior `ob login` + `ob sync-setup` (interactive, one-time).
export PATH="$HOME/.nix-profile/bin:$HOME/.npm-global/bin:$PATH"
exec ob sync --path "$HOME/atlas" --continuous
