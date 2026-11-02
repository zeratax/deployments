#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# 01 image the UGOS system NVMe (read-only) as the rollback for everything from 05 on: the dry
# run's step-08 pipeline (lib-image.sh), pulled from surface. It replaces the dry run's image,
# which is days old by now. The gate for 05: the second read of the source must hash like the
# stream (checked here), and verify-image.sh must pass on surface (05 wants its raw hash).
#   installer-01-image-system-disk stream [--recipient AGE1...] [--plain]
#   installer-01-image-system-disk push <user@host> <remote-dir> [--recipient AGE1...] [--plain]
# Hashes: /run/installer/01-system-disk.sha256 ("<sha256>  raw|zst|age|reread").
# shellcheck source=lib-installer.sh
. "${BASH_SOURCE[0]%/*}/lib-installer.sh"
image_system_disk_main 01-image-system-disk 00-preflight "$@"
