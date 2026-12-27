# Unit tests for the dashboard (hosts/nas/dashboard/): reading the kernel's tables, whose connection it is,
# the sums, what counts as healthy, what the control helper refuses. No VM; that is tests/dashboard.nix.
#
# checks.x86_64-linux.dashboard-unit (tests/default.nix):  nix build path:.#checks.x86_64-linux.dashboard-unit -L
{ pkgs }:
pkgs.runCommand "nas-dashboard-test" { nativeBuildInputs = [ pkgs.python3 ]; } ''
  cp ${./dashboard}/*.py .
  python3 -m unittest discover -s . -p 'test_*.py' -v
  touch $out
''
