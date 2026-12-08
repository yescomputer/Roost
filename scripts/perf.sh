#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [ "${1:-}" = --help ]; then
  python3 scripts/perf-report.py --help
  exit 0
fi
./scripts/test-ios.sh Roost-Perf
python3 scripts/perf-report.py "$@"
