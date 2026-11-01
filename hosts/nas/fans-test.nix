# Unit tests for the fan control (hosts/nas/fans/): fan curves, and the daemon's sysfs logic
# against a fake sysfs tree. Pure logic, no hardware, no root.
#
#   nix build --impure --expr 'import ./hosts/nas/fans-test.nix { pkgs = import <nixpkgs> { }; }'
#
# `{ pkgs }:` -> derivation, so the flake can wire it into `checks` as it likes.
{ pkgs }:
pkgs.runCommand "nas-fans-test" { nativeBuildInputs = [ pkgs.python3 ]; } ''
  cp ${./fans}/*.py .
  python3 -m py_compile fancurve.py fanctl.py
  python3 -m unittest discover -s . -p 'test_*.py' -v
  touch $out
''
