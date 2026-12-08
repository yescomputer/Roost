#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
for argument in "$@"; do
  case "$argument" in
    --scratch-path|--scratch-path=*|--build-path|--build-path=*|--package-path|--package-path=*)
      echo 'FAIL: reuse Packages/RoostKit/.build; per-run build directories are disabled' >&2
      exit 2
      ;;
  esac
done
exec python3 scripts/run-host-tests.py "$@"
