#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
./scripts/bootstrap.sh
python3 scripts/check-portable.py
python3 scripts/gen-contracts.py --check
./scripts/lint.sh
./scripts/test-core.sh
./scripts/build.sh
./scripts/archive.sh --unsigned
./scripts/test-ios.sh Roost-Unit
# UI tests take tens of minutes and run only when asked for.
if [ "${ROOST_UI_TESTS:-0}" = 1 ]; then
  ./scripts/test-ios.sh Roost-UI
elif [ "${ROOST_UI_SMOKE:-0}" = 1 ]; then
  ./scripts/test-ios.sh Roost-Smoke
else
  echo 'UI skipped; ROOST_UI_SMOKE=1 selects three core cases; ROOST_UI_TESTS=1 runs the full suite.'
fi
