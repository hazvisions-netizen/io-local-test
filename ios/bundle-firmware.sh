#!/usr/bin/env bash
# Put the io-local build made by io-local/build-candidate.sh into Lens/Resources/Firmware, for the next
# build of the app. upload.sh calls this. It stops when there is no build or it did not pass its audit.
# STOCK_ZIP is RayNeo's file, as for build-candidate.sh: it is compared with, and nothing of it is copied.
# Without the folder Lens builds as well, and then brings no firmware of its own.
set -euo pipefail
exec python3 -B "$(dirname "$0")/../io-local/tools/bundle_firmware.py" "$@"
