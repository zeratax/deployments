# roam/dev-shell.nix without a VM and without Nix: a stand-in for `nix develop` that sets what a real dev shell
# sets, counts its runs, and fails or takes its time when told to. Run it in CI: a mistake in a file every bash
# reads can start processes without end.
{ pkgs }:
let
  fakeNix = pkgs.writeShellScriptBin "nix" ''
    while [ "$1" != -c ]; do
      [ "$1" = --profile ] && profile=$2
      shift
    done
    shift
    echo run >>"$HOME/runs"
    sleep "$(cat "$HOME/slow" 2>/dev/null || echo 0)"
    if [ -e "$HOME/broken" ]; then
      echo "unrelated line"
      echo "       error: undefined variable 'nodejs'" >&2
      exit 1
    fi
    touch "$HOME/shell-env"
    ln -sfn "$HOME/shell-env" "$profile"
    echo "welcome from the shellHook"
    export PATH=/dev-shell/bin:$PATH TMPDIR=/gone stdenv=/x buildInputs= NIX_BUILD_TOP=/gone
    export LD_LIBRARY_PATH=/libs HOOK=$'it\'s "two\nlines" $HOME'
    exec "$@"
  '';
  loader = import ../roam/dev-shell.nix {
    inherit pkgs;
    folders = [ "/build/home/project" ];
    waitSeconds = 2;
    nix = fakeNix;
  };
in
pkgs.runCommand "roam-dev-shell-test" { } ''
  res=$out
  ulimit -u 400 # should it loop after all
  export HOME=/build/home TMPDIR=/build/tmp
  unset stdenv
  mkdir -p $HOME/project/sub $HOME/other $HOME/project-two $TMPDIR
  touch $HOME/{project,other,project-two}/flake.nix
  runs() { [ "$(wc -l <$HOME/runs)" = "$1" ] || { echo "nix ran $(wc -l <$HOME/runs) times, not $1"; exit 1; }; }
  is() { [ "$1" = "$2" ] || { printf 'got:  %s\nwant: %s\n' "$1" "$2"; exit 1; }; }
  run() { (cd "$1" && BASH_ENV=${loader} ${pkgs.bash}/bin/bash -c "$2" 2>&1); }

  echo "a folder that isn't named, and one whose name only begins the same"
  is "$(run $HOME/other 'echo "$PATH"')" "$PATH"
  is "$(run $HOME/project-two 'echo "$PATH"')" "$PATH"
  [ ! -e $HOME/runs ]

  echo "the shell's variables, without its temporary folder, its build variables and the hook's text"
  is "$(run $HOME/project 'echo "$PATH|$LD_LIBRARY_PATH|$TMPDIR|''${stdenv-}|''${NIX_BUILD_TOP-}"')" \
    "/dev-shell/bin:$PATH|/libs|$TMPDIR||$NIX_BUILD_TOP"
  is "$(run $HOME/project 'echo "$HOOK"')" $'it\'s "two\nlines" $HOME'
  echo "from a folder below; once, also in a shell started from it"
  is "$(run $HOME/project/sub 'bash -c "echo \$PATH"')" "/dev-shell/bin:$PATH"
  runs 1

  echo "a command in strict mode"
  (cd $HOME/project && BASH_ENV=${loader} ${pkgs.bash}/bin/bash -euo pipefail -c 'echo "$LD_LIBRARY_PATH"' | grep -qx /libs)

  echo "never inside itself, even with BASH_ENV still set"
  is "$(cd $HOME/project && ROAM_DEV_SHELL_BUSY=1 BASH_ENV=${loader} ${pkgs.bash}/bin/bash -c 'echo "$PATH"')" "$PATH"
  is "$(run $HOME/project 'echo "''${ROAM_DEV_SHELL_BUSY-gone}"')" gone

  echo "a changed flake is built again, the old one cleaned up"
  echo 1 >$HOME/project/flake.lock
  run $HOME/project true
  runs 2
  is "$(find $HOME/.cache/roam-dev-shell -type f ! -name lock ! -name '*.log' | wc -l)" 1

  echo "a shell whose store path is gone is built again"
  rm $HOME/shell-env
  is "$(run $HOME/project 'echo "$LD_LIBRARY_PATH"')" /libs
  runs 3

  echo "a broken flake: one line, the command still runs, and no new try each time"
  echo 2 >$HOME/project/flake.lock
  touch $HOME/broken
  out=$(run $HOME/project 'echo "ran with $PATH"; exit 3') && exit 1 || is $? 3
  grep -qx "ran with $PATH" <<<"$out"
  grep -q "undefined variable 'nodejs'" <<<"$out"
  is "$(wc -l <<<"$out")" 2
  run $HOME/project true
  runs 4
  rm $HOME/broken

  echo "a slow build doesn't hold the command, commands beside each other build once"
  echo 3 >$HOME/project/flake.lock
  echo 5 >$HOME/slow
  for i in 1 2 3; do run $HOME/project 'echo went on' >$HOME/out$i & done
  wait
  for i in 1 2 3; do grep -q "still being built" $HOME/out$i; grep -qx "went on" $HOME/out$i; done
  sleep 6
  is "$(run $HOME/project 'echo "$LD_LIBRARY_PATH"')" /libs
  runs 5
  touch "$res"
''
