#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
FILES=()
for file in Miroc/Miroc/Features/FormatConverter/*.swift; do
  case "$file" in *View.swift|*Views.swift) ;; *) FILES+=("$file");; esac
done
TEST_BINARY="$(mktemp -t Miroc-AudioExtractionTests)"
trap 'rm -f "$TEST_BINARY"' EXIT
swiftc -parse-as-library "${FILES[@]}" \
  Miroc/Miroc/Features/VideoEditor/VideoEditProject.swift \
  Miroc/Miroc/Features/VideoEditor/EditAudioMeter.swift \
  Miroc/Miroc/Features/AudioExtraction/AudioExtractionProject.swift \
  Miroc/Miroc/Features/AudioExtraction/ExtractionPreferences.swift \
  Miroc/Miroc/Features/AudioExtraction/AudioExtractionService.swift \
  Miroc/Miroc/Features/AudioExtraction/AudioExtractionModel.swift \
  Miroc/Miroc/Features/AudioExtraction/AudioExtractionProjectStore.swift \
  Tests/AudioExtractionSmokeTests.swift -o "$TEST_BINARY"
MIROC_TEST_CODEC_BUNDLE="$PWD/Miroc/Miroc/Resources/Codecs.bundle" "$TEST_BINARY"
