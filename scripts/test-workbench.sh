#!/bin/bash
# Full workbench gate: static checks, both packages' tests, then the chat hosting tests
# in a foreground app. Ends with a summary. The Mac must be unlocked and left alone.
#
#   D_DEVELOPMENT_ROOT     test data, logs and models (default: D-Development beside the
#                          main checkout)
#   D_WORKBENCH_CACHE      Swift build cache (default: BuildCaches/D-Workbench beside it)
#   D_TEST_TEMP_DIR        scratch space for tests (default: Tests/Workbench in the data root)
#   D_TEST_WORKBENCH_ROOT  scratch space for media tests (default: D_TEST_TEMP_DIR)
#   D_TEST_WAN_TOKENIZER   folder with the four Wan tokenizer files (default: the
#                          installed Wan2.1-T2V-1.3B copy in the data root)
#   D_GLASS_EVIDENCE_DIR   folder with synthetic.mp4 and synthetic.wav; render tests also
#                          write there (default: Media in D_TEST_TEMP_DIR, generated)
#
# Arguments go to `swift test`; with any argument only that selection runs.
set -euo pipefail
PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
fail() { echo "test-workbench: $1" >&2; exit 2; }
# A worktree keeps no data beside itself; its main checkout does.
MAIN_CHECKOUT="$(dirname "$(git -C "$PROJECT_ROOT" rev-parse --path-format=absolute --git-common-dir)")"
DEVELOPMENT_ROOT="${D_DEVELOPMENT_ROOT:-$(dirname "$MAIN_CHECKOUT")/D-Development}"
WORKBENCH_CACHE="${D_WORKBENCH_CACHE:-$(dirname "$MAIN_CHECKOUT")/BuildCaches/D-Workbench}"
[ -d "$DEVELOPMENT_ROOT" ] || fail "缺少测试数据目录 $DEVELOPMENT_ROOT。请连接外置磁盘，或设置 D_DEVELOPMENT_ROOT。"
export D_TEST_TEMP_DIR="${D_TEST_TEMP_DIR:-$DEVELOPMENT_ROOT/Tests/Workbench}"
export D_TEST_WORKBENCH_ROOT="${D_TEST_WORKBENCH_ROOT:-$D_TEST_TEMP_DIR}"
export D_TEST_WAN_TOKENIZER="${D_TEST_WAN_TOKENIZER:-$DEVELOPMENT_ROOT/Models/Wan2.1-T2V-1.3B/google/umt5-xxl}"
for file in special_tokens_map.json spiece.model tokenizer.json tokenizer_config.json; do
  [ -f "$D_TEST_WAN_TOKENIZER/$file" ] || fail "缺少 $D_TEST_WAN_TOKENIZER/$file。请把 D_TEST_WAN_TOKENIZER 设为含四个 Wan 分词器文件的目录。"
done
mkdir -p "$D_TEST_TEMP_DIR" "$D_TEST_WORKBENCH_ROOT" "$DEVELOPMENT_ROOT/Logs"
if [ -z "${D_GLASS_EVIDENCE_DIR:-}" ]; then
  export D_GLASS_EVIDENCE_DIR="$D_TEST_TEMP_DIR/Media"
  mkdir -p "$D_GLASS_EVIDENCE_DIR"
  [ -f "$D_GLASS_EVIDENCE_DIR/synthetic.mp4" ] && [ -f "$D_GLASS_EVIDENCE_DIR/synthetic.wav" ] \
    || swift "$PROJECT_ROOT/scripts/tests/make-test-media.swift" "$D_GLASS_EVIDENCE_DIR"
fi
for file in synthetic.mp4 synthetic.wav; do
  [ -f "$D_GLASS_EVIDENCE_DIR/$file" ] || fail "缺少 $D_GLASS_EVIDENCE_DIR/$file。请取消设置 D_GLASS_EVIDENCE_DIR 以自动生成，或补上该文件。"
done
[ -w "$D_TEST_TEMP_DIR" ] && [ -w "$D_TEST_WORKBENCH_ROOT" ] || fail "测试目录不可写：$D_TEST_TEMP_DIR 或 $D_TEST_WORKBENCH_ROOT"

python3 "$PROJECT_ROOT/scripts/check-architecture.py"
python3 "$PROJECT_ROOT/scripts/check-model-neutral.py"
python3 -B "$PROJECT_ROOT/scripts/check-engine-catalog.py"
python3 -B "$PROJECT_ROOT/scripts/check-model-support.py"
python3 "$PROJECT_ROOT/scripts/check-ui-consistency.py"
python3 "$PROJECT_ROOT/scripts/generate-text-nodes.py"
# Exercise both accepted and rejected registrations before compiling a host.
# All mutated catalogs live under the caller's dedicated test root.
(
  cd "$PROJECT_ROOT"
  TMPDIR="$D_TEST_TEMP_DIR" python3 -B -m unittest \
    scripts.tests.test_text_nodes scripts.tests.test_model_materials \
    scripts.tests.test_registered_backends scripts.tests.test_registered_text \
    scripts.tests.test_workbench_summary scripts.tests.test_architecture scripts.tests.test_model_neutral \
    scripts.tests.test_engine_catalog scripts.tests.test_model_support scripts.tests.test_process_scope
)
# Installer and backend must accept the same exact pinned model files. Keep the
# resource in both standalone packages, and reject drift at the integration gate.
if ! cmp -s "$PROJECT_ROOT/Packages/UI/Sources/DWorkbench/Models/Resources/flux2-klein-model.json" \
  "$PROJECT_ROOT/Backends/MLX/Sources/DMLXBackend/Resources/flux2-klein-model.json"; then
  echo "Model catalog differs from the backend's fixed manifest." >&2
  exit 1
fi

# CPU fixtures do not run models. The integration test target still compiles MLX.
# Keep dependency selection locked; caller may pass filter/cache/job options.
LOG="$DEVELOPMENT_ROOT/Logs/workbench-package-tests.log"
LOGS=("$LOG")
SELECTION=("$@")
# Window tests need an active app, so the UI bundle runs in the foreground host below.
# These suites synchronously hold Vision, media encoders or backup checkpoints
# while another task has to run to release them. Don't exhaust the cooperative
# pool with unrelated work. Keep the deadlines and parallel progress tests.
EXCLUSIVE='^DWorkbenchTests\.(ProjectBackupTests|DocumentTextExtractorTests|VideoMediaInspectorTests|CreativeResolutionTests|CreativeVideoTests|VideoProjectStoreTests|VideoProjectSessionTests|VideoAVMediaInspectorTests|WorkflowExternalVideoServicesTests)(/|$)'
[ $# -gt 0 ] || SELECTION=(--skip "^UITests\.|$EXCLUSIVE")
status=0
swift build --build-tests --package-path "$PROJECT_ROOT/Packages/UI" --scratch-path "$WORKBENCH_CACHE" \
  --force-resolved-versions --skip-update
swift test --package-path "$PROJECT_ROOT/Packages/UI" --scratch-path "$WORKBENCH_CACHE" \
  --force-resolved-versions --skip-update "${SELECTION[@]}" 2>&1 | tee "$LOG" || status=$?
if [ "$status" -ne 0 ] && ! grep -qE "^✘ Test |^Test Case .* failed" "$LOG"; then
  fail "swift test 以 $status 结束，没有对应的失败记录。日志：$LOG"
fi

if [ $# -eq 0 ]; then
  ISOLATED="$DEVELOPMENT_ROOT/Logs/workbench-media-backup-tests.log"
  LOGS+=("$ISOLATED")
  isolated_status=0
  swift test --package-path "$PROJECT_ROOT/Packages/UI" --scratch-path "$WORKBENCH_CACHE" \
    --force-resolved-versions --skip-update --skip-build --no-parallel --filter "$EXCLUSIVE" \
    2>&1 | tee "$ISOLATED" || isolated_status=$?
  if [ "$isolated_status" -ne 0 ] && ! grep -qE "^✘ Test |^Test Case .* failed" "$ISOLATED"; then
    fail "swift test 以 $isolated_status 结束，没有对应的失败记录。日志：$ISOLATED"
  fi
  for method in cancellationForwardsToDetachedCopy rotatedRasterPDFKeepsHorizontalWord validSoftwareH264PreservesFractionalRateBytesAndInput; do
    grep -Fq "◇ Test $method(" "$ISOLATED" || fail "缺少测试 $method"
    if grep -Fq "◇ Test $method(" "$LOG"; then fail "重复执行 $method"; fi
  done
  grep -Fq '◇ Test quickAndServiceShareLiveEventsAcrossPollsAndAttempts(' "$LOG" || fail "缺少进度测试"
  BIN="$(swift build --show-bin-path --package-path "$PROJECT_ROOT/Packages/UI" --scratch-path "$WORKBENCH_CACHE" 2>/dev/null)"
  bash "$PROJECT_ROOT/scripts/tests/test-declared-workbench.sh" "$BIN" "$D_TEST_TEMP_DIR" "$D_GLASS_EVIDENCE_DIR"
  HOST="$D_TEST_TEMP_DIR/foreground-host/D-Tests.app/Contents/MacOS/host"
  DEVELOPER="$(xcode-select -p)/Platforms/MacOSX.platform/Developer"
  mkdir -p "$(dirname "$HOST")"
  cat > "$(dirname "$HOST")/../Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>first-test.workbench-foreground-tests</string><key>CFBundleExecutable</key><string>host</string><key>CFBundlePackageType</key><string>APPL</string><key>NSHighResolutionCapable</key><true/></dict></plist>
PLIST
  swiftc "$PROJECT_ROOT/scripts/tests/foreground-test-host.swift" -o "$HOST" \
    -F "$DEVELOPER/Library/Frameworks" -I "$DEVELOPER/usr/lib" -L "$DEVELOPER/usr/lib" \
    -Xlinker -rpath -Xlinker "$DEVELOPER/Library/Frameworks" -Xlinker -rpath -Xlinker "$DEVELOPER/usr/lib"
  TEST_BUNDLE="$BIN/UITests.xctest"
  export TEST_BUNDLE NSUnbufferedIO=YES
  # Start from this shell so the host keeps its file access, then bring it forward.
  foreground() {
    local log="$DEVELOPMENT_ROOT/Logs/$1" code=0; shift
    "$HOST" "$@" > "$log" 2>&1 & local host=$!
    # The host requests activation itself and refuses to run without it. A
    # LaunchServices error on the extra activation must not orphan that process.
    sleep 0.5
    if kill -0 "$host" 2>/dev/null && ! open "${HOST%/Contents/*}"; then
      echo "Activation request failed. Checking the foreground host result ($host)." >&2
    fi
    wait "$host" || code=$?
    LOGS+=("$log")
    [ "$code" -ne 3 ] || fail "前台宿主没有取得前台。请保持屏幕解锁、不要切换应用，然后重跑。"
    if [ "$code" -ne 0 ] && ! grep -qE "^✘ Test |^Test Case .* failed" "$log"; then
      fail "前台宿主以 $code 结束，没有对应的失败记录。日志：$log"
    fi
  }
  foreground workbench-ui-tests.log --no-parallel
  for class in ChatDynamicBottomHostingTests ChatQuoteSelectionHostingTests; do
    foreground "workbench-$class.log" --xctest "$class"
  done
fi
python3 "$PROJECT_ROOT/scripts/summarize-workbench-tests.py" "${LOGS[@]}"
