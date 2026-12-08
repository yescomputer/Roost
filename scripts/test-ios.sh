#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
ROOST_TEST_PLAN="${1:-Roost-Unit}"
case "$ROOST_TEST_PLAN" in Roost-Unit|Roost-UI|Roost-Perf|Roost-Smoke) ;; *) echo 'Unknown test plan' >&2; exit 2 ;; esac
if [ "$#" -gt 0 ]; then shift; fi
exec python3 scripts/run-ios-tests.py "$ROOST_TEST_PLAN" "$@"
