#!/usr/bin/env bash
set -euo pipefail

# just build-host と同じ表記。異なる Host の値で上書きしない。
revision="$(git describe --always --dirty)"
if [[ "$UPLOAD" == true ]]; then
  [[ "$revision" != *-dirty && "$HOST_REVISION" == "$revision" ]] || {
    echo "::error::Build the Host from this clean revision ($revision) before publishing."
    exit 1
  }
  [[ "$BUILD_NUMBER" =~ ^[1-9][0-9]{9}$ && "$BUILD_NUMBER" -gt 2026122901 ]] || {
    echo "::error::Use a new YYYYMMDDnn build number above 2026122901."
    exit 1
  }
fi
printf 'PADBRIDGE_COMMIT=%s\n' "$revision" > "$TESTFLIGHT_TEMP/arguments"
if ! command -v xcodegen >/dev/null; then
  HOMEBREW_NO_AUTO_UPDATE=1 brew install xcodegen
fi
xcodegen generate
