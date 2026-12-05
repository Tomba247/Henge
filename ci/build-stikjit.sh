#!/usr/bin/env bash
# Rebuild StikJIT 2.0.1 with full-width debugserver addresses. Its shipped
# nine-digit packet format truncates JIT mappings above 0xfffffffff on iPads.
# 2.0.1 is StikJIT's iOS 27 release (Xcode 27.1): 1.9.0's helper hung after the
# setup check passed on iOS 27.0.1 (enable never answered; Henge gave up at 90 s).
set -euo pipefail

HENGE_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
STIKJIT_ROOT="${1:?StikJIT checkout path required}"
STIKJIT_VERSION=2.0.1
STIKJIT_REV=b3e01a30ded4cd0b27cf1b6bd42f123bbdf49c3a

git clone --depth 1 --branch "$STIKJIT_VERSION" https://github.com/StikDebug/StikJIT.git "$STIKJIT_ROOT"
test "$(git -C "$STIKJIT_ROOT" rev-parse HEAD)" = "$STIKJIT_REV"
git -C "$STIKJIT_ROOT" apply "$HENGE_ROOT/ci/stikjit-high-address.patch"

cd "$STIKJIT_ROOT"
xcodegen generate
xcodebuild archive -project StikJIT.xcodeproj -scheme StikJIT -configuration Release \
    -sdk iphoneos -destination 'generic/platform=iOS' -archivePath build/StikJIT \
    BUILD_LIBRARY_FOR_DISTRIBUTION=YES CODE_SIGNING_ALLOWED=NO -quiet
xcodebuild -create-xcframework \
    -framework build/StikJIT.xcarchive/Products/Library/Frameworks/StikJIT.framework \
    -output StikJIT.xcframework
