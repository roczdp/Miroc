#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
TEST_BINARY="$(mktemp -t Miroc-SizeExportSmokeTests)"
trap 'rm -f "$TEST_BINARY"' EXIT
FILES=()
for file in Miroc/Miroc/Features/FormatConverter/*.swift Miroc/Miroc/Features/SizeControlledExport/*.swift; do
  case "$file" in *View.swift|*Views.swift) ;; *) FILES+=("$file");; esac
done
swiftc -parse-as-library "${FILES[@]}" Miroc/Miroc/Features/VideoEditor/VideoEditProject.swift Tests/SizeExportSmokeTests.swift -o "$TEST_BINARY"
"$TEST_BINARY"
