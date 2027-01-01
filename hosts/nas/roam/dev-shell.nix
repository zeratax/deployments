# The dev shell of a folder's flake for every command in a folder VM (vm.nix, `devShells`), without `nix
# develop`: bash reads $BASH_ENV before it runs `bash -c …`, which is how Roam runs an agent's commands.
#
# - Only for the folders named: a dev shell decides which programs run, so not any repository an agent clones.
# - The environment is built once per flake.nix + flake.lock and kept in ~/.cache/roam-dev-shell, so a command
#   pays a few ms. The build goes on in the background: a command waits `waitSeconds` for it at most.
# - Everything the shell sets, its shellHook's variables included, except the temporary folder and what only a
#   Nix build needs (`skip`). The hook runs when the environment is built, not before every command.
# - It never runs inside itself (ROAM_DEV_SHELL_BUSY).
# - A flake that doesn't build never stops a command: it gets one line on stderr and the VM's own tools.
#
# Gives the file for BASH_ENV. Test: ../tests/roam-dev-shell.nix.
{
  pkgs,
  folders, # absolute paths, each with a flake.nix
  waitSeconds ? 60,
  retryMinutes ? 10, # until a flake that failed is tried again unchanged
  nix ? pkgs.nix,
}:
let
  inherit (pkgs) lib;

  # build ROOT FILE: writes ROOT's dev shell to FILE, as bash.
  build = pkgs.writeShellApplication {
    name = "roam-dev-shell-build";
    excludeShellChecks = [ "SC2016" ]; # written out for another shell to expand
    runtimeInputs = [
      pkgs.coreutils
      pkgs.findutils
      pkgs.util-linux
      pkgs.gitMinimal
      nix
    ];
    inheritPath = false;
    text = ''
      root=$1 file=$2 path=$3
      dir=$(dirname "$file")
      exec 9>"$dir/lock"
      flock 9
      # Another command's build finished meanwhile.
      if [ -e "$file" ]; then exit 0; fi

      env=$(mktemp "$dir/env.XXXXXX")
      new=$(mktemp "$dir/new.XXXXXX")
      trap 'rm -f "$env" "$new"' EXIT
      tools=$PATH
      # The hook sees the command's PATH; what Nix puts before it is the shell's.
      if ! PATH=$tools:$path nix develop --no-write-lock-file --profile "$dir/profile" "$root" \
        -c ${lib.getExe pkgs.bash} -c 'env -0 >"$1"' _ "$env" >"$file.log" 2>&1 9>&-; then
        mv "$file.log" "$file.failed"
        exit 1
      fi

      # ~/.cache outlives the VM's store disk: without the shell's own path the file is worth nothing.
      printf '[ -e %q ] || return 1\n' "$(readlink -f "$dir/profile")" >"$new"
      while IFS= read -r -d "" line; do
        name=''${line%%=*} value=''${line#*=}
        [[ $name =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
        case $name in
          # skip: the shell itself and its temporary folder
          _ | PWD | OLDPWD | HOME | USER | LOGNAME | SHELL | SHLVL | TERM | TMP | TEMP | TMPDIR | TEMPDIR) continue ;;
          # skip: only a Nix build needs these (stdenv's own are the lower-case ones)
          NIX_BUILD_TOP | NIX_BUILD_CORES | NIX_STORE | NIX_GCROOT | NIX_LOG_FD | CONFIG_SHELL | HOST_PATH | SOURCE_DATE_EPOCH) continue ;;
          PATH) printf 'export PATH=%q"$PATH"\n' "''${value%"$tools:$path"}" ;;
          BASH_ENV | ROAM_DEV_SHELL* | __* | [a-z]*) continue ;;
          *)
            [ "$value" != "''${!name-}" ] || continue
            printf 'export %s=%q\n' "$name" "$value"
            ;;
        esac
      done <"$env" >>"$new"
      mv "$new" "$file"
      # Of earlier versions of the flake.
      find "$dir" -maxdepth 1 -type f ! -name lock ! -name "$(basename "$file")*" -delete
    '';
  };

  # Starts the build unless it failed lately, waits a while, and says so when there is no dev shell.
  start = pkgs.writeShellApplication {
    name = "roam-dev-shell-start";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.findutils
      pkgs.gnugrep
      pkgs.util-linux
    ];
    inheritPath = false;
    text = ''
      root=$1 file=$2 path=$3
      unset BASH_ENV # for the build as well
      mkdir -p "$(dirname "$file")"
      failed=$(find "$file.failed" -mmin -${toString retryMinutes} 2>/dev/null || true)
      if [ -z "$failed" ]; then
        rm -f "$file.failed"
        # Its own session and no open output of the command's, which would wait for it.
        setsid -f ${lib.getExe build} "$root" "$file" "$path" </dev/null >/dev/null 2>&1
        for ((i = 0; i < ${toString waitSeconds} * 5; i++)); do
          if [ -e "$file" ]; then exit 0; fi
          if [ -e "$file.failed" ]; then break; fi
          sleep 0.2
        done
      fi
      if [ -e "$file.failed" ]; then
        why=$(grep -m 1 'error: .' "$file.failed" || tail -n 1 "$file.failed")
        echo "dev shell: $root/flake.nix doesn't build, so only the basic tools are here:$why (all of it: $file.failed)" >&2
      else
        echo "dev shell: $root/flake.nix is still being built; until then only the basic tools are here" >&2
      fi
    '';
  };
in
pkgs.writeText "roam-dev-shell.bash" ''
  # Read by every `bash -c` (BASH_ENV), so: fast, silent, and never in a command's way.
  __roam_dev_shell() {
    local root=$PWD file key
    # Whatever is started from in here and is bash reads this file again: it must end at once, or each one
    # starts the next, without end.
    [ -z "''${ROAM_DEV_SHELL_BUSY-}" ] || return 0
    local -x ROAM_DEV_SHELL_BUSY=1
    while :; do
      case $root in ${
        lib.concatMapStringsSep " | " lib.escapeShellArg folders
      }) break ;; "") return 0 ;; esac
      root=''${root%/*}
    done
    # Loaded already, by the shell this one was started from.
    [ "''${ROAM_DEV_SHELL-}" != "$root" ] && [ -e "$root/flake.nix" ] || return 0
    key=$({ ${pkgs.coreutils}/bin/cat "$root/flake.nix" "$root/flake.lock" 2>/dev/null || :; } | ${pkgs.coreutils}/bin/sha256sum) || return 0
    file=''${XDG_CACHE_HOME:-$HOME/.cache}/roam-dev-shell/''${root//\//_}/''${key%% *}
    if [ -e "$file" ] && . "$file"; then
      export ROAM_DEV_SHELL=$root
      return 0
    fi
    ${pkgs.coreutils}/bin/rm -f "$file"
    BASH_ENV= ${lib.getExe start} "$root" "$file" "$PATH"
    if [ -e "$file" ] && . "$file"; then export ROAM_DEV_SHELL=$root; fi
    return 0
  }
  __roam_dev_shell
  unset -f __roam_dev_shell
''
