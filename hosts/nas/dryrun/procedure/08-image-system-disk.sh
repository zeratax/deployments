#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# 08 image the UGOS system NVMe (read-only) as the UGOS rollback; the pipeline, its checks and
# its usage are in lib-image.sh (shared with the installer's step 01):
#   dryrun-08-image-system-disk stream [--recipient AGE1...] [--plain]
#   dryrun-08-image-system-disk push <user@host> <remote-dir> [--recipient AGE1...] [--plain]
# shellcheck source=lib.sh
. "${BASH_SOURCE[0]%/*}/lib.sh"
# shellcheck source=lib-image.sh
. "${BASH_SOURCE[0]%/*}/lib-image.sh"
image_system_disk_main 08-image-system-disk 00-preflight "$@"
