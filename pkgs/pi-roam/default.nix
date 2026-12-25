# Pi Roam (server + CLI) from npm, on Node's official binary: Roam needs Node >= 26.15.1, and
# nixpkgs-nas has 26.14.0. Unpatched (no changes to Roam's access rules).
#
# Update: in an empty folder, `echo '{"name":"pi-roam-lock","private":true}' > package.json`, then
#   npm install --package-lock-only --ignore-scripts --save-exact @earendil-works/pi-roam@VERSION
# and copy package-lock.json here. Raise nodeVersion when Roam's `engines.node` asks for more
# (hash: nodejs.org/dist/vX.Y.Z/SHASUMS256.txt).
#
# Roam's own updater does not apply: the npm build has none (server upgrades come only through
# the binary installer, which this replaces). Plugins install into the data directory and are
# limited by /etc/pi/pi.json (hosts/nas/pi-roam.nix).
{
  lib,
  stdenv,
  stdenvNoCC,
  fetchurl,
  importNpmLock,
  makeWrapper,
  patchelf,
}:

let
  packageLock = lib.importJSON ./package-lock.json;
  package = packageLock.packages."";

  nodeVersion = "26.15.1";
  node =
    {
      x86_64-linux = {
        arch = "x64";
        sha256 = "382e7f8a496c242fcfa2063d23d7904cb5b0629a6cb059e26548f047511e41ae";
      };
    }
    .${stdenv.hostPlatform.system};
in
stdenvNoCC.mkDerivation {
  pname = "pi-roam";
  version = package.dependencies."@earendil-works/pi-roam";

  src = fetchurl {
    url = "https://nodejs.org/dist/v${nodeVersion}/node-v${nodeVersion}-linux-${node.arch}.tar.xz";
    inherit (node) sha256;
  };
  npmDeps = importNpmLock { inherit package packageLock; };

  nativeBuildInputs = [
    makeWrapper
    patchelf
  ];
  # Keep the prebuilt binaries as shipped: pi-env (for every SSH target), esbuild.
  dontFixup = true;

  installPhase = ''
    root=$out/lib/pi-roam
    mkdir -p $out/bin "$root/node"
    mv bin lib LICENSE "$root/node/"
    patchelf --set-interpreter '${stdenv.cc.bintools.dynamicLinker}' \
      --set-rpath '${lib.makeLibraryPath [ stdenv.cc.cc.lib ]}' "$root/node/bin/node"

    export HOME=$TMPDIR
    cp "$npmDeps"/package*.json .
    "$root/node/bin/node" "$root/node/lib/node_modules/npm/bin/npm-cli.js" ci \
      --offline --ignore-scripts --no-audit --no-fund --no-bin-links
    rm -f node_modules/.package-lock.json
    mv node_modules "$root/"

    roam="$root/node_modules/@earendil-works/pi-roam"
    makeWrapper "$root/node/bin/node" "$out/bin/pi-roam" --add-flags "$roam/dist/pi-roam.js"
  '';

  doInstallCheck = true;
  installCheckPhase = ''
    export HOME=$TMPDIR
    test "$("$out/bin/pi-roam" --version)" = "$version"
    cd "$out/lib/pi-roam"
    test "$(node_modules/@earendil-works/pi-env/bin/pi-env-linux-${node.arch}/pi-env --version)" = "pi-env $version"
    node/bin/node -e 'require("esbuild").transformSync("const x: number = 1", { loader: "ts" })'
  '';

  meta = {
    description = "Pi Roam server and CLI";
    homepage = "https://pi.dev/roam";
    mainProgram = "pi-roam";
    platforms = [ "x86_64-linux" ];
  };
}
