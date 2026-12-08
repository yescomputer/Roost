#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
xcodebuild -version
xcrun swift --version
python3 --version
python3 scripts/apple_environment.py
echo 'Optional local push checks: install once with python3 scripts/install-hooks.py (existing hooks are preserved).'
