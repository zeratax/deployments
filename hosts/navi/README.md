# navi — old ThinkPad → NixOS 26.05

Currently NixOS **21.05** (unpatched), user `motoko`. Goal: clean 26.05 build like surface's
`~/git/nixos-config`, minus Surface bits, keeping the existing **encrypted btrfs**.

## Verify ON navi first (before wiping anything)

- [ ] Firmware is **UEFI** and **Secure Boot capable** (`bootctl status`, BIOS setup)
- [ ] **TPM2 present** (`ls /sys/class/tpm`, `systemd-cryptenroll --tpm2-device=list`) — enables
      passphrase-less LUKS auto-unlock (the "encryption not a pain" win)
- [ ] Exact ThinkPad model → matching `nixos-hardware` module + CPU microcode
- [ ] LUKS container + btrfs **subvolume layout** (`lsblk -f`, `/etc/crypttab`, `btrfs subvol list`)
- [ ] Nothing important lives ONLY on navi (e.g. the "s3cret" folder — confirm it's on the NAS)
      before deleting `motoko` + its files

## Then build here (`hosts/navi/default.nix`)

- ThinkPad hardware module + generated `hardware-configuration.nix` (keep existing disk, no repartition)
- Bootloader: reuse surface's **Limine + secure-boot auto-enroll**
- **TPM2 LUKS** enrollment (`systemd-cryptenroll --tpm2`) for auto-unlock, bound to secure-boot state
- Single **`jonaa`** user (drop `motoko`), wired to `dotfiles.homeConfigurations."jonaa@navi"`
- **Auto nix-gc** (`nix.gc.automatic` weekly + `nix.optimise.automatic`) — neither surface nor dotfiles has it yet
- Install onto the existing LUKS/btrfs via **nixos-anywhere** from surface, then deploy-rs for updates
