#!/usr/bin/env bash
#
# build-xcframeworks.sh
#
# Builds the binary artifacts every non-SwiftPM channel ships, from one place:
# the release workflow, PR CI and a local run all call this script, so what CI
# checks is what the release publishes.
#
#   UseSenseSDK.xcframework.zip       dynamic; MediaPipe face mesh linked in;
#                                     every resource (model, segmenter, fonts,
#                                     privacy manifest) at the framework root
#   UseSenseAddress.xcframework.zip   optional Human at Address module
#   UseSenseAR.xcframework.zip        optional door scan (links ARKit)
#   UseSenseMediaPipe.xcframeworks.zip  the patched MediaPipe bundle that
#                                     UseSenseMediaPipe.podspec downloads
#   checksums.txt                     sha256 of every zip (the Flutter and
#                                     React Native wrappers verify these)
#
# CocoaPods Trunk is read-only from 2026-12-02, so these zips on the GitHub
# release are how the wrappers and manual integrators get the iOS SDK.
# SwiftPM builds from source (Package.swift) with MediaPipe as a binary target.
#
# Usage: scripts/build-xcframeworks.sh [output-dir]   (default: build/release)
# Needs Xcode and XcodeGen (brew install xcodegen).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-$ROOT/build/release}"
WORK="$ROOT/build/xcframework-work"
mkdir -p "$OUT" "$WORK"

VERSION="$(sed -nE 's/.*public static let version = "([^"]+)".*/\1/p' "$ROOT/Sources/UseSense/UseSense.swift")"
[ -n "$VERSION" ] || { echo "ERROR: could not read UseSense.version" >&2; exit 1; }
for spec in UseSenseSDK UseSenseMediaPipe UseSenseAddress UseSenseAR; do
  v="$(sed -nE "s/^[[:space:]]*s\.version[[:space:]]*=[[:space:]]*'([^']+)'.*/\1/p" "$ROOT/$spec.podspec")"
  if [ "$v" != "$VERSION" ]; then
    echo "ERROR: $spec.podspec is $v but UseSense.version is $VERSION (RELEASING.md, version bump checklist)" >&2
    exit 1
  fi
done
echo "==> UseSense iOS $VERSION"

# 1. The patched, symbol-isolated MediaPipe bundle.
MP="$WORK/mediapipe"
bash "$ROOT/scripts/vendor-mediapipe.sh" "$MP"
rm -rf "$MP/fw" && mkdir -p "$MP/fw"
unzip -q "$MP/UseSenseMediaPipe.xcframeworks.zip" -d "$MP/fw"
cp "$MP/UseSenseMediaPipe.xcframeworks.zip" "$OUT/"
# One zip per MediaPipe xcframework: the form a SwiftPM binary target takes.
# Package.swift pins these from a fixed release (mediapipe-<version>-<n>), not
# from each SDK release, so their checksums never change under a tag.
mkdir -p "$OUT/spm-mediapipe"
for fw in MediaPipeTasksVision MediaPipeTasksCommon; do
  rm -f "$OUT/spm-mediapipe/$fw.xcframework.zip"
  (cd "$MP/fw" && ditto -c -k --sequesterRsrc --keepParent "$fw.xcframework" "$OUT/spm-mediapipe/$fw.xcframework.zip")
  cp "$MP/fw/LICENSE" "$MP/fw/MEDIAPIPE_NOTICE.txt" "$OUT/spm-mediapipe/" 2>/dev/null || true
done
# SwiftPM's checksum is the zip's sha256.
(cd "$OUT/spm-mediapipe" && shasum -a 256 ./*.xcframework.zip > checksums.txt)

# 2. The framework project. XcodeGen expands ${USESENSE_VERSION} and
#    ${MEDIAPIPE_DIR} in project.yml.
export USESENSE_VERSION="$VERSION"
export MEDIAPIPE_DIR="$MP/fw"
(cd "$ROOT/XCFrameworkBuild" && xcodegen generate --quiet)

archive() { # scheme destination archive-name
  xcodebuild archive \
    -project "$ROOT/XCFrameworkBuild/UseSenseSDK.xcodeproj" \
    -scheme "$1" \
    -configuration Release \
    -destination "$2" \
    -archivePath "$WORK/$3.xcarchive" \
    -derivedDataPath "$WORK/dd" \
    SKIP_INSTALL=NO \
    BUILD_LIBRARY_FOR_DISTRIBUTION=YES \
    CODE_SIGNING_ALLOWED=NO \
    -quiet
}

for scheme in UseSenseSDK UseSenseAddress UseSenseAR; do
  echo "==> Archiving $scheme"
  archive "$scheme" 'generic/platform=iOS' "$scheme-ios"
  archive "$scheme" 'generic/platform=iOS Simulator' "$scheme-sim"
  rm -rf "$WORK/$scheme.xcframework"
  xcodebuild -create-xcframework \
    -framework "$WORK/$scheme-ios.xcarchive/Products/Library/Frameworks/$scheme.framework" \
    -framework "$WORK/$scheme-sim.xcarchive/Products/Library/Frameworks/$scheme.framework" \
    -output "$WORK/$scheme.xcframework"
done

# 3. Fail here, not on a customer's phone, if a framework is incomplete.
bash "$ROOT/scripts/verify-xcframeworks.sh" "$WORK" "$VERSION"

# 4. Zip (ditto keeps the layout SwiftPM and CocoaPods expect) and checksum.
for scheme in UseSenseSDK UseSenseAddress UseSenseAR; do
  rm -f "$OUT/$scheme.xcframework.zip"
  (cd "$WORK" && ditto -c -k --sequesterRsrc --keepParent "$scheme.xcframework" "$OUT/$scheme.xcframework.zip")
done
(cd "$OUT" && shasum -a 256 UseSenseSDK.xcframework.zip UseSenseAddress.xcframework.zip \
  UseSenseAR.xcframework.zip UseSenseMediaPipe.xcframeworks.zip > checksums.txt)
cat "$OUT/checksums.txt"
echo "==> Wrote $OUT"
