#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
python3 scripts/local_artifacts.py --prepare
ROOST_DESTINATION="$(python3 scripts/apple_environment.py --destination)"
# Xcode can sync catalog metadata even when compiler extraction is disabled.
finish() {
  local status=$?
  python3 scripts/string_catalogs.py || status=$?
  python3 scripts/local_artifacts.py --check || status=$?
  exit "$status"
}
trap finish EXIT
xcodebuild build-for-testing -workspace Roost.xcworkspace -scheme Roost -testPlan Roost-Unit -configuration Debug \
  -disableAutomaticPackageResolution \
  -destination "$ROOST_DESTINATION" -parallel-testing-enabled NO \
  -derivedDataPath .build/DerivedData CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=-
