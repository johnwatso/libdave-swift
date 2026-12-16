#!/bin/bash
# Print only the matching Developer directory on stdout. Never change xcode-select.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd -P)"
source "$root/Native/versions.env"
applications="${1:-/Applications}"
arch="$(uname -m)"
if [[ "$arch" != arm64 ]]; then
  echo "Native rebuild requires arm64, found $arch" >&2
  exit 1
fi

# Runner images contain aliases, and the default can change independently of
# the image label. A broken or incomplete installation must not mask a match.
expected="$(printf 'Xcode %s\nBuild version %s' "$XCODE_VERSION" "$XCODE_BUILD_VERSION")"
for developer in "$applications"/Xcode*.app/Contents/Developer; do
  [[ -d "$developer" ]] || continue
  if ! version="$(DEVELOPER_DIR="$developer" xcodebuild -version 2>/dev/null)"; then
    echo "$developer is unavailable" >&2
    continue
  fi
  printf '%s\n%s\n' "$developer" "$version" >&2
  [[ "$version" == "$expected" ]] || continue
  if ! sdk="$(DEVELOPER_DIR="$developer" xcrun --no-cache --sdk macosx --show-sdk-build-version)"; then
    continue
  fi
  echo "macOS SDK build $sdk" >&2
  [[ "$sdk" == "$SDK_BUILD_VERSION" ]] || continue
  printf '%s\n' "$developer"
  exit 0
done
echo "Missing Xcode $XCODE_VERSION ($XCODE_BUILD_VERSION) with macOS SDK $SDK_BUILD_VERSION" >&2
exit 1
