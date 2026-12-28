#!/bin/bash
# D-RC-01 A4. Use the matching SwiftPM debug build including the internal
# saveChatState beforeRename callback. No package resolution or app launch.
set -euo pipefail
unset CDPATH
umask 077
ulimit -c 0
: "${D_TEST_TEMP_DIR:?Set an existing dedicated test directory}"
: "${D_WORKBENCH_CACHE:?Set the matching workbench scratch path}"
here="$(cd "$(dirname "$0")" && pwd -P)"
bin="$(cd "$D_WORKBENCH_CACHE/debug" && pwd -P)"
base="$(cd "$D_TEST_TEMP_DIR" && pwd -P)"
[[ "$base" != / && -d "$bin/UI_DWorkbench.bundle" && -d "$bin/DPlatform_DLanguageResources.bundle" ]] || {
    echo "Missing DWorkbench debug bundle or invalid test root" >&2
    exit 2
}
run="$(mktemp -d "$base/save-crash.XXXXXXXX")"
echo "A4 evidence: $run"
export TMPDIR="$run" D_TEST_TEMP_DIR="$run" D_TEST_WORKBENCH_ROOT="$run"
cd "$run"
ln -s "$bin/UI_DWorkbench.bundle" UI_DWorkbench.bundle
ln -s "$bin/DPlatform_DLanguageResources.bundle" DPlatform_DLanguageResources.bundle
if [[ -f "$bin/libDWorkbench.a" ]]; then
    inputs=(-I "$bin" -I "$bin/Modules" -I "$bin/CSystem.build" "$bin/libDWorkbench.a" -lz)
else
    inputs=(-I "$bin/Modules" -I "$bin/CSystem.build"
        "$bin"/{DWorkbench,DMedia,DDocuments,DCore,DLanguageResources,DInference,ZIPFoundation,MCP,Logging,EventSource,SystemPackage,CSystem}.build/*.o -lz)
fi
swiftc -swift-version 6 -D DEBUG -parse-as-library -target arm64-apple-macosx26.0 \
    -module-cache-path "$run/modules" "$here/SaveCrash.swift" "${inputs[@]}" \
    -o "$run/SaveCrash" 2>&1 | tee build.log
"$run/SaveCrash" 2>&1 | tee run.log
