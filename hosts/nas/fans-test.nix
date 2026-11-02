# Unit tests for the fan control (hosts/nas/fans/): fan curves, and the daemon's sysfs logic and
# fail-safe alerts against a fake sysfs tree. Pure logic, no hardware, no root.
#
# checks.x86_64-linux.fans (tests/default.nix):  nix build path:.#checks.x86_64-linux.fans -L
{ pkgs }:
pkgs.runCommand "nas-fans-test" { nativeBuildInputs = [ pkgs.python3 ]; } ''
  cp ${./fans}/*.py .
  python3 -m py_compile fancurve.py fanctl.py
  python3 -m unittest discover -s . -p 'test_*.py' -v
  touch $out
''
