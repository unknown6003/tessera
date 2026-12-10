#!/usr/bin/env bash
# Fast deterministic gates. No Xcode, network, signing keys, or package install needed.
# Runs on macOS and Linux. Usage: tools/check-hygiene.sh
set -euo pipefail
cd "$(dirname "$0")/.."
export PYTHONDONTWRITEBYTECODE=1

GUARD="$(command -v gtimeout || command -v timeout || true)"
bounded() {
  local limit="$1"
  shift
  if [[ -n "$GUARD" ]]; then
    "$GUARD" --signal=TERM --kill-after=10s "$limit" "$@"
  else
    "$@"
  fi
}

printf '%s\n' '== repo hygiene (Python, shell, JS, JSON, credentials, Xcode project)'
bounded 300s python3 -B -m unittest tools/test_repo_hygiene.py

printf '%s\n' '== CI and release helper property tests'
bounded 300s python3 -B -m unittest tools/test_tool_properties.py

if command -v node >/dev/null 2>&1; then
  printf '%s\n' '== brand geometry property tests'
  bounded 120s node --test tools/brand-properties.mjs
else
  printf '%s\n' 'node not found: skipped brand geometry tests' >&2
fi

printf '%s\n' 'Hygiene gates passed.'
