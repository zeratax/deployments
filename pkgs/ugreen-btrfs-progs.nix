# UGREEN's btrfs-progs fork (v6.2 + UGOS additions), only for its `btrfstune --ugacl <0|1>`,
# which sets/clears the proprietary UGACL incompat bit (62) on UGOS pools.
#
# Binaries are installed with a `ugreen-` prefix so they can never shadow the stock
# btrfs-progs on PATH. Use the stock tools for everything except the ugacl flag.
{
  lib,
  stdenv,
  fetchFromGitHub,
  autoconf,
  automake,
  pkg-config,
  e2fsprogs,
  libuuid,
  lzo,
  zlib,
  zstd,
  udev,
}:

stdenv.mkDerivation {
  pname = "ugreen-btrfs-progs";
  version = "6.2-ugreen-unstable-2026-06-11";

  src = fetchFromGitHub {
    owner = "ugreen-opensource";
    repo = "btrfs-progs";
    rev = "bc1e27e366743852a006ff619fcf3cae856eb30d";
    hash = "sha256-DIRGKbWLUwR7dVRGVsOwQe0cp3FlJ8s61UoqZ431/X8=";
  };

  nativeBuildInputs = [
    autoconf
    automake
    pkg-config
  ];

  # The fork keeps its macros in ./m4 and only autogen.sh passes `-I m4`; plain
  # autoreconf fails with "undefined or overquoted macro: AC_DEFINE".
  preConfigure = ''
    ./autogen.sh
  '';
  buildInputs = [
    e2fsprogs
    libuuid
    lzo
    zlib
    zstd
    udev
  ];

  configureFlags = [
    "--disable-documentation"
    "--disable-python"
    "--disable-convert"
    "--disable-backtrace"
  ];

  # UGREEN's cmds/usrquota.c misses includes; GCC 14 turned implicit declarations into
  # errors. The functions exist (common/help.c, common/open-utils.c), so this links fine.
  env.NIX_CFLAGS_COMPILE = "-Wno-error=implicit-function-declaration";

  # Only the two tools we need, so unrelated build breakage in an old tree can't block us.
  buildFlags = [
    "btrfstune"
    "btrfs"
  ];

  installPhase = ''
    runHook preInstall
    install -Dm755 btrfstune $out/bin/ugreen-btrfstune
    install -Dm755 btrfs $out/bin/ugreen-btrfs
    runHook postInstall
  '';

  doInstallCheck = true;
  installCheckPhase = ''
    $out/bin/ugreen-btrfstune --help 2>&1 | grep -q -- '--ugacl'
  '';

  meta = {
    description = "UGREEN's btrfs-progs fork; provides ugreen-btrfstune --ugacl";
    homepage = "https://github.com/ugreen-opensource/btrfs-progs";
    license = lib.licenses.gpl2Only;
    platforms = lib.platforms.linux;
    mainProgram = "ugreen-btrfstune";
  };
}
