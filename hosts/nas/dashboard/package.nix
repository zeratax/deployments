# The dashboard's code and page (../dashboard.nix), and `demo settings`: the page with made-up data (demo.py).
{ pkgs }:
let
  inherit (pkgs) lib;
  plex = pkgs.ibm-plex.override { families = [ "mono" ]; };
  subset = pkgs.python3.withPackages (p: [
    p.fonttools
    p.brotli
  ]);
  # The engine of every browser on an iPhone.
  webkit = pkgs.playwright-driver.browsers.override {
    withChromium = false;
    withChromiumHeadlessShell = false;
    withFirefox = false;
    withFfmpeg = false;
  };
in
rec {
  code = pkgs.runCommand "nas-dashboard" { nativeBuildInputs = [ subset ]; } ''
    mkdir -p $out
    cp ${./.}/*.py ${./.}/*.sql $out/
    rm $out/test_*.py
    cp -r ${./static} $out/static
    chmod u+w $out/static
    # IBM Plex Mono, only the letters Western names need: the page loads nothing from other servers.
    for weight in Regular SemiBold; do
      pyftsubset ${plex}/share/fonts/truetype/IBMPlexMono-$weight.ttf --flavor=woff2 --layout-features='*' \
        --unicodes=U+0020-017F,U+2010-2026,U+2190-2193,U+00B7 --output-file=$out/static/plex-$weight.woff2
    done
  '';

  demo =
    settings:
    pkgs.writeShellScript "nas-dashboard-demo" ''
      export CHROMIUM=${lib.getExe pkgs.chromium}
      export PLAYWRIGHT_BROWSERS_PATH=${webkit} PLAYWRIGHT_SKIP_VALIDATE_HOST_REQUIREMENTS=true
      # WebKit draws with OpenGL: in software, where there is no driver (a build, a CI machine).
      export LIBGL_ALWAYS_SOFTWARE=1 EGL_PLATFORM=surfaceless LIBGL_DRIVERS_PATH=${pkgs.mesa}/lib/dri GBM_BACKENDS_PATH=${pkgs.mesa}/lib/gbm
      export __EGL_VENDOR_LIBRARY_FILENAMES=${pkgs.mesa}/share/glvnd/egl_vendor.d/50_mesa.json
      exec ${pkgs.python3.withPackages (p: [ p.playwright ])}/bin/python3 ${code}/demo.py ${settings} "$@"
    '';
}
