#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
FILES=()
for file in Miroc/Miroc/Features/FormatConverter/*.swift; do
  case "$file" in *View.swift|*Views.swift) ;; *) FILES+=("$file");; esac
done
swiftc -parse-as-library "${FILES[@]}" Tests/ConverterSmokeTests.swift -o /tmp/Miroc-ConverterSmokeTests
MIROC_TEST_CODEC_BUNDLE="$PWD/Miroc/Miroc/Resources/Codecs.bundle" /tmp/Miroc-ConverterSmokeTests
