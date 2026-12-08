#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
python3 scripts/local_artifacts.py --prepare
work=.build/response-reading-benchmark
mkdir -p "$work"
finish() {
  local status=$?
  rm -f -- "$work/main.swift" "$work/benchmark" || status=$?
  rmdir -- "$work" || status=$?
  exit "$status"
}
trap finish EXIT
cp scripts/bench-response-reading.swift "$work/main.swift"
swiftc -O -swift-version 6 \
  Packages/RoostKit/Sources/RoostIdentity/JSONValue.swift \
  Packages/RoostKit/Sources/RoostIdentity/JSONParsing.swift \
  "$work/main.swift" -o "$work/benchmark"
"$work/benchmark" "$@"
