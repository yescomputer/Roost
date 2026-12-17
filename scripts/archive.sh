#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [ "${1:-}" = --help ] || [ $# -eq 0 ]; then
  echo 'Usage: scripts/archive.sh --unsigned | --export TEAM_ID EXPORT_OPTIONS_PLIST'
  echo 'Unsigned archives validate the device SDK only. Export is local; uploading is rejected.'
  exit 0
fi
if [ "$1" = --unsigned ] && [ $# -eq 1 ]; then
  ROOST_ARCHIVE_DIR="$(python3 scripts/local_artifacts.py --start-output release --pid "$$")"
  finish() {
    local status=$?
    python3 scripts/local_artifacts.py --finish-archive "$ROOST_ARCHIVE_DIR" --status "$status" || status=$?
    python3 scripts/local_artifacts.py --check || status=$?
    exit "$status"
  }
  trap finish EXIT
  python3 scripts/check-release.py --begin "$ROOST_ARCHIVE_DIR"
  xcodebuild archive -project Roost.xcodeproj -scheme Roost -configuration Release \
    -disableAutomaticPackageResolution \
    -derivedDataPath .build/ReleaseDerivedData \
    -destination 'generic/platform=iOS' -archivePath "$ROOST_ARCHIVE_DIR/Roost.xcarchive" \
    CODE_SIGNING_ALLOWED=NO 2>&1 | tee "$ROOST_ARCHIVE_DIR/archive.log"
  python3 scripts/string_catalogs.py
  python3 scripts/check-release.py "$ROOST_ARCHIVE_DIR/Roost.xcarchive"
  echo 'Unsigned archive validated; summary retained in .build/evidence/, archive binary removed; current log retained'
elif [ "$1" = --export ] && [ $# -eq 3 ]; then
  ROOST_EXPORT_OPTIONS="$(python3 -c 'from pathlib import Path; import sys; print(Path(sys.argv[1]).resolve())' "$3")"
  python3 - "$ROOST_EXPORT_OPTIONS" <<'PY'
import plistlib
import sys
with open(sys.argv[1], 'rb') as stream:
    options = plistlib.load(stream)
if options.get('destination', 'export') != 'export' or not options.get('method'):
    raise SystemExit('BLOCKED: explicit distribution method and local export destination required; upload is not supported')
PY
  ROOST_ARCHIVE_DIR="$(python3 scripts/local_artifacts.py --start-output release-export --pid "$$")"
  finish() {
    local status=$?
    python3 scripts/local_artifacts.py --finish-output "$ROOST_ARCHIVE_DIR" --status "$status" || status=$?
    exit "$status"
  }
  trap finish EXIT
  python3 scripts/check-release.py --begin "$ROOST_ARCHIVE_DIR"
  xcodebuild archive -project Roost.xcodeproj -scheme Roost -configuration Release \
    -disableAutomaticPackageResolution \
    -derivedDataPath .build/ReleaseDerivedData \
    -destination 'generic/platform=iOS' -archivePath "$ROOST_ARCHIVE_DIR/Roost.xcarchive" DEVELOPMENT_TEAM="$2" 2>&1 | tee "$ROOST_ARCHIVE_DIR/archive.log"
  python3 scripts/string_catalogs.py
  python3 scripts/check-release.py "$ROOST_ARCHIVE_DIR/Roost.xcarchive"
  xcodebuild -exportArchive -archivePath "$ROOST_ARCHIVE_DIR/Roost.xcarchive" \
    -exportOptionsPlist "$ROOST_EXPORT_OPTIONS" -exportPath "$ROOST_ARCHIVE_DIR/export" \
    2>&1 | tee "$ROOST_ARCHIVE_DIR/export.log"
  python3 scripts/check-release.py --export-directory "$ROOST_ARCHIVE_DIR/export" \
    --source-record "$ROOST_ARCHIVE_DIR/release-source.json"
else
  echo 'Invalid arguments; see scripts/archive.sh --help' >&2
  exit 2
fi
