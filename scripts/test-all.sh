#!/bin/zsh
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "$0")" && pwd)"
REPO_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"
BUILD_DIR="$(mktemp -d "${TMPDIR:-/tmp}/dect-smoke-suite.XXXXXX")"
SMOKE_BIN="$BUILD_DIR/dect-smoke"

cleanup() {
  rm -rf "$BUILD_DIR"
}
trap cleanup EXIT

echo "==> Compiling unified smoke-test binary (-DSMOKE_TEST)..."
/usr/bin/xcrun clang -target arm64-apple-macos14.0 -O2 -Wno-tautological-compare \
  -c "$REPO_ROOT/Tools/VorbisPreview.c" -o "$BUILD_DIR/VorbisPreview.o"

/usr/bin/xcrun swiftc \
  -target arm64-apple-macos14.0 \
  -parse-as-library \
  -DSMOKE_TEST \
  -framework AppKit \
  -framework SwiftUI \
  -import-objc-header "$REPO_ROOT/Tools/VorbisPreview.h" \
  "$REPO_ROOT"/Sources/*.swift \
  "$BUILD_DIR/VorbisPreview.o" \
  -o "$SMOKE_BIN"

PASSED=0
run_suite() {
  local label="$1"
  shift
  echo ""
  echo "==> [$label]"
  "$SMOKE_BIN" "$@"
  PASSED=$((PASSED + 1))
}

run_suite "P0/P1/P2 Optimization Suite" --optimization-smoke
run_suite "Activity Schedule Suite" --schedule-smoke
run_suite "Clipboard Suite" --clipboard-smoke
run_suite "Cell Editing Suite" --cell-editing-smoke
run_suite "Grid Geometry Suite" --grid-geometry-smoke
run_suite "Translation Settings Suite" --translation-settings-smoke
run_suite "Project Presentation Suite" --project-presentation-smoke
run_suite "GitLab Cloud Suite" --gitlab-cloud-smoke
run_suite "Audio Workspace Suite" --audio-smoke
run_suite "Close Behavior Suite" --close-smoke

if [[ "${RUN_UPDATER_SMOKE:-0}" == "1" ]]; then
  run_suite "Updater Suite" --updater-smoke
fi

if [[ -n "${1:-}" && -d "$1" ]]; then
  PROJECT_DIR="$1"
  echo ""
  echo "==> Running real-project suites against: $PROJECT_DIR"
  run_suite "Schedule (Real)" --schedule-smoke "$PROJECT_DIR"
  run_suite "Audio (Real)" --audio-smoke "$PROJECT_DIR"
  if [[ -f "$PROJECT_DIR/Config/Datas/TbLanguage.xlsx" ]]; then
    run_suite "Language Write (Real)" --write-smoke "$PROJECT_DIR/Config/Datas/TbLanguage.xlsx"
    run_suite "Language Batch Write (Real)" --batch-write-smoke "$PROJECT_DIR/Config/Datas/TbLanguage.xlsx"
  fi
fi

echo ""
echo "========================================="
echo "ALL $PASSED SMOKE SUITES PASSED!"
echo "========================================="
