#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
swift format lint --strict -r Packages/RoostKit/Sources Packages/RoostKit/Tests Roost RoostShareExtension RoostActionExtension \
  RoostTests RoostUITests RoostUITestSupport
swift format lint --strict Packages/RoostKit/Package.swift
