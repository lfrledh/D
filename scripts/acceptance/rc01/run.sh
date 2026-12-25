#!/bin/bash
# D-RC-01: use a dedicated external run and isolated homes. Do not invoke as root.
set -eu
set -o pipefail
umask 077
cd "$(dirname "$0")/../../.."
mode="${1:-components}"
case "$mode" in components|all|audit|inputs) ;; *) echo "components | audit | inputs | all" >&2; exit 64;; esac
: "${E:?existing QA run directory required}"
: "${D_WORKBENCH_CACHE:?existing dedicated SwiftPM scratch directory required}"
: "${D_DEVELOPMENT_RESOURCES:?prepared offline resources required}"
export E D_WORKBENCH_CACHE D_DEVELOPMENT_RESOURCES
here=scripts/acceptance/rc01
python3 -I -B - <<'PY'
from pathlib import Path
import os,re,shutil
v=Path('/Volumes/CodexProjects')
e=Path(os.environ['E'])
dev=v/'Codex/D-Development'
if not v.is_mount() or os.getuid()==0 or e.parent!=dev/'AgentTrials/D-REL-01' or not re.fullmatch(r'run-\d{8}-[A-Za-z0-9-]+',e.name):
    raise SystemExit('please specify a D-REL-01 run on the mounted development volume')
for p in (e/'evidence',e/'tools',Path(os.environ['D_WORKBENCH_CACHE']),Path(os.environ['D_DEVELOPMENT_RESOURCES'])):
    if not p.is_dir() or p.resolve()!=p or v not in p.parents or p.stat().st_uid!=os.getuid() or p.stat().st_dev!=v.stat().st_dev:
        raise SystemExit('expected an existing, owned physical directory on the development SSD')
if shutil.disk_usage(v).free<60000000000: raise SystemExit('60 GB required before building')
PY
out=$(mktemp -d "$E/evidence/rc01-auto-XXXXXXXX")
echo "$out"
exec > >(tee "$out/run.log") 2>&1
git rev-parse HEAD > "$out/source"
export D_TEST_TEMP_DIR="$out/tmp" TMPDIR="$out/tmp"
mkdir "$TMPDIR"
failure=0
run() {
  local title=$1 code
  shift
  if "$@";then code=0; else code=$?; failure=1; fi
  printf "%s\t%d\n" "$title" "$code" | tee -a "$out/status.tsv"
  return "$code"
}
idle() {
  "$out/gate" observe rc01 && test "$(stat -f %u /dev/console)" = "$(id -u)"
}
case "$mode" in
  inputs|all)
    for i in Photos FindHistory WindowMovie DragGesture;do
      run "$i" swiftc -swift-version 6 -parse-as-library -target arm64-apple-macosx26.0 "$here/$i.swift" -o "$out/$i" || :
    done
    run DragSource swiftc -swift-version 6 -target arm64-apple-macosx26.0 "$here/DragSource.swift" -o "$out/DragSource" || :
    if [ -x "$out/Photos" ];then run images "$out/Photos" generate "$out/inputs" || :; fi
    run history python3 -I -B "$here/long-history.py" "$E/evidence/d16-${out##*-}" || :
    run copies python3 -I -B scripts/check-ui-consistency.py || :
    ;;
esac
[ "$mode" = inputs ] || swiftc scripts/qa-input-gate.swift -o "$out/gate"
case "$mode" in
  components|all)
    git diff --quiet HEAD -- Packages/UI/Sources Sources || exit 77
    test -z "$(git ls-files --others --exclude-standard -- Packages/UI/Sources Sources)" || exit 77
    git ls-files -z Packages/UI/Sources Sources | xargs -0 shasum -a 256 > "$out/source-before"
    if run build swift build --build-system native --target UI --package-path Packages/UI --scratch-path "$D_WORKBENCH_CACHE" --force-resolved-versions --skip-update;then
      git ls-files -z Packages/UI/Sources Sources | xargs -0 shasum -a 256 > "$out/source-after"
      cmp "$out/source-before" "$out/source-after"
      idle || exit 75
      run panels bash "$here/panels.sh" "$D_WORKBENCH_CACHE" "$E" || :
    fi
    ;;
esac
case "$mode" in
  audit|all)
    for lang in zh-Hans en;do
      idle || exit 75
      run "audit-$lang" bash "$here/audit.sh" --run-isolated "$lang" || { echo "Inspect audit outcome before another GUI run";break; }
    done
    ;;
esac
exit "$failure"
