#!/bin/bash
# From a source checkout: builds Lenticular.app, packs dist/Lenticular.pkg and opens the installer.
# (To install a release: curl -fsSL https://raw.githubusercontent.com/au12/Lenticular/main/get.sh | bash)
set -euo pipefail
cd "$(dirname "$0")"
./build.sh
scripts/make_pkg.sh
open dist/Lenticular.pkg
