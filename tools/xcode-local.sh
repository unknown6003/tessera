#!/usr/bin/env bash
# Local macOS build/test helper that shares persistent DerivedData and SwiftPM
# checkouts across worktrees and serializes concurrent xcodebuild runs.
#
# Usage:
#   tools/xcode-local.sh build [Debug|Release] [-- extra xcodebuild args...]
#   tools/xcode-local.sh test  [Debug|Release] [-- extra xcodebuild args...]
#
# Environment overrides:
#   TESSERA_CACHE_DIR      Base cache dir (default: ~/Library/Caches/Tessera)
#   TESSERA_DERIVED_DATA   DerivedData path (default: $TESSERA_CACHE_DIR/DerivedData)
#   TESSERA_SPM_CACHE      SwiftPM packages path (default: $TESSERA_CACHE_DIR/spm)
#   TESSERA_XCODE_JOBS     Optional xcodebuild -jobs limit
#   TESSERA_LOCK_TIMEOUT   Seconds to wait for another local build (default: 1800)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

usage() {
  cat >&2 <<'EOF'
Usage: tools/xcode-local.sh [--dry-run] [--regen] <build|test> [Debug|Release] [-- extra xcodebuild args...]
EOF
  exit 2
}

DRY_RUN=0
REGEN=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --regen) REGEN=1; shift ;;
    -h|--help) usage ;;
    *) break ;;
  esac
done

[[ $# -ge 1 ]] || usage
ACTION="$1"
shift
case "$ACTION" in
  build|test) ;;
  *) usage ;;
esac

CONFIG="Debug"
if [[ $# -gt 0 ]]; then
  case "$1" in
    Debug|Release) CONFIG="$1"; shift ;;
  esac
fi

if [[ $# -gt 0 && "$1" == "--" ]]; then
  shift
fi
EXTRA_ARGS=("$@")

CACHE_DIR="${TESSERA_CACHE_DIR:-$HOME/Library/Caches/Tessera}"
DERIVED_DATA="${TESSERA_DERIVED_DATA:-$CACHE_DIR/DerivedData}"
SPM_CACHE="${TESSERA_SPM_CACHE:-$CACHE_DIR/spm}"
LOCK_DIR="$CACHE_DIR/xcodebuild.lock"
LOCK_TIMEOUT="${TESSERA_LOCK_TIMEOUT:-1800}"

CMD=(
  xcodebuild
  -project Tessera.xcodeproj
  -scheme Tessera
  -destination platform=macOS
  -derivedDataPath "$DERIVED_DATA"
  -clonedSourcePackagesDirPath "$SPM_CACHE"
  -configuration "$CONFIG"
)
if [[ -n "${TESSERA_XCODE_JOBS:-}" ]]; then
  CMD+=(-jobs "$TESSERA_XCODE_JOBS")
fi
CMD+=(
  "PRODUCT_BUNDLE_IDENTIFIER=com.abdwy.\$(PRODUCT_NAME:rfc1034identifier).Local"
  "CODE_SIGN_IDENTITY=-"
  "CODE_SIGN_STYLE=Manual"
  "DEVELOPMENT_TEAM="
  "$ACTION"
)
if [[ ${#EXTRA_ARGS[@]} -gt 0 ]]; then
  CMD+=("${EXTRA_ARGS[@]}")
fi

if [[ "$DRY_RUN" -eq 1 ]]; then
  printf '%s\n' "${CMD[@]}"
  exit 0
fi

mkdir -p "$DERIVED_DATA" "$SPM_CACHE"

LOCK_HELD=0
release_lock() {
  if [[ "$LOCK_HELD" -eq 1 ]]; then
    rm -rf "$LOCK_DIR"
    LOCK_HELD=0
  fi
}
trap release_lock EXIT INT TERM

acquire_lock() {
  local waited=0
  while ! mkdir "$LOCK_DIR" 2>/dev/null; do
    if [[ -f "$LOCK_DIR/pid" ]]; then
      local owner=""
      owner="$(cat "$LOCK_DIR/pid" 2>/dev/null || true)"
      if [[ -n "$owner" ]] && ! kill -0 "$owner" 2>/dev/null; then
        rm -rf "$LOCK_DIR"
        continue
      fi
    fi
    if [[ "$waited" -ge "$LOCK_TIMEOUT" ]]; then
      printf 'Timed out after %ss waiting for %s\n' "$LOCK_TIMEOUT" "$LOCK_DIR" >&2
      exit 1
    fi
    sleep 1
    waited=$((waited + 1))
  done
  printf '%s\n' "$$" > "$LOCK_DIR/pid"
  LOCK_HELD=1
}

acquire_lock

if [[ "$REGEN" -eq 1 || ! -f Tessera.xcodeproj/project.pbxproj ]]; then
  if command -v xcodegen >/dev/null 2>&1; then
    xcodegen generate
  elif [[ ! -f Tessera.xcodeproj/project.pbxproj ]]; then
    printf 'xcodegen is required to generate Tessera.xcodeproj\n' >&2
    exit 1
  fi
fi

export SO_CI=1
export TEST_RUNNER_SO_CI=1
"${CMD[@]}"
