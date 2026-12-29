#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
TEST_BINARY="$(mktemp -t Miroc-VideoEditSmokeTests)"
trap 'rm -f "$TEST_BINARY"' EXIT
swiftc -parse-as-library \
  Miroc/Miroc/Features/VideoEditor/VideoEditProject.swift \
  Miroc/Miroc/Features/VideoEditor/EditAudioMeter.swift \
  Miroc/Miroc/Features/VideoEditor/VideoEditService.swift \
  Miroc/Miroc/Features/VideoEditor/VideoEditModel.swift \
  Miroc/Miroc/Features/VideoEditor/VideoEditProjectStore.swift \
  Tests/VideoEditSmokeTests.swift -o "$TEST_BINARY"
"$TEST_BINARY"
