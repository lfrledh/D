#!/bin/bash
# D-RC-01 B10/D17. Uses a prebuilt SwiftPM UI target. Never resolves packages.
set -euo pipefail
umask 077
if [[ $# != 2 ]]; then
    echo "usage: bash panels.sh /Volumes/.../swiftpm-scratch /Volumes/.../existing-evidence-directory" >&2
    exit 64
fi
here="$(cd -P "$(dirname "$0")" && pwd -P)"
exec python3 -I -B "$here/PanelShots/panels.py" "$1" "$2"
