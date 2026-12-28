#!/bin/bash
# Run before signing/notarizing the outer application with the same identity.
set -euo pipefail
APP_PATH="${1:?Usage: sign-bundle.sh /path/to/Miroc.app 'Developer ID Application: ...'}"
IDENTITY="${2:--}"
BUNDLE="$APP_PATH/Contents/Resources/Codecs.bundle"
for library in "$BUNDLE/"*.dylib; do
  codesign --force --options runtime --timestamp --sign "$IDENTITY" "$library"
done
