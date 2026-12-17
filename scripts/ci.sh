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
