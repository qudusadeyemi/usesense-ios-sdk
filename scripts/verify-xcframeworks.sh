#!/usr/bin/env bash
#
# verify-xcframeworks.sh <dir-with-xcframeworks> <version>
#
# Checks the frameworks build-xcframeworks.sh made before anything is zipped.
# Each check is a fault an integrator would otherwise meet at run time:
#   - a resource missing from the framework (no face mesh model, no
#     segmenter, no fonts, no privacy manifest);
#   - MediaPipe not linked in (face mesh silently off: isReady=false);
#   - a stale CFBundleShortVersionString;
#   - no .swiftinterface (the app cannot import the module on another Xcode).
set -euo pipefail
DIR=$1; VERSION=$2
fail=0
err() { echo "ERROR: $*" >&2; fail=1; }

for slice in ios-arm64 ios-arm64_x86_64-simulator; do
  sdk="$DIR/UseSenseSDK.xcframework/$slice/UseSenseSDK.framework"
  [ -d "$sdk" ] || { err "missing $sdk"; continue; }
  for f in face_landmarker.task selfie_multiclass_256x256.tflite PrivacyInfo.xcprivacy \
           DMSans-Regular.ttf DMSans-Medium.ttf DMSans-SemiBold.ttf Outfit-Bold.ttf \
           Outfit-ExtraBold.ttf JetBrainsMono-Regular.ttf JetBrainsMono-Medium.ttf; do
    [ -f "$sdk/$f" ] || err "UseSenseSDK ($slice) has no $f"
  done
  # MediaPipe must be defined inside UseSenseSDK, not left for the app to link.
  # -F: in a basic regex BSD grep reads the `$` of OBJC_CLASS_$_ as an anchor.
  defined="$(nm -m "$sdk/UseSenseSDK" 2>/dev/null | grep -v undefined | grep -cF 'OBJC_CLASS_$_MPP' || true)"
  undefined="$(nm -u "$sdk/UseSenseSDK" 2>/dev/null | grep -cF 'OBJC_CLASS_$_MPP' || true)"
  echo "    UseSenseSDK ($slice): $defined MediaPipe classes defined, $undefined undefined"
  # Counted, not grep -q: with pipefail, grep -q closing the pipe early makes
  # nm die of SIGPIPE and the check fail on a good framework.
  landmarker="$(nm -m "$sdk/UseSenseSDK" 2>/dev/null | grep -v undefined | grep -cF 'OBJC_CLASS_$_MPPFaceLandmarker' || true)"
  if [ "$landmarker" = "0" ]; then
    err "UseSenseSDK ($slice) does not contain MediaPipe (MPPFaceLandmarker)"
  fi
  if [ "$undefined" != "0" ]; then
    err "UseSenseSDK ($slice) leaves MediaPipe symbols undefined"
  fi
  for m in UseSenseSDK UseSenseAddress UseSenseAR; do
    fw="$DIR/$m.xcframework/$slice/$m.framework"
    [ -d "$fw" ] || { err "missing $fw"; continue; }
    v="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$fw/Info.plist")"
    [ "$v" = "$VERSION" ] || err "$m ($slice) Info.plist says $v, expected $VERSION"
    ls "$fw/Modules/$m.swiftmodule/"*.swiftinterface >/dev/null 2>&1 || err "$m ($slice) has no .swiftinterface"
    [ -f "$fw/PrivacyInfo.xcprivacy" ] || err "$m ($slice) has no PrivacyInfo.xcprivacy"
  done
done

# An app must be able to import every module with only these frameworks on its
# search path. A public `import MediaPipeTasksVision` in the SDK put MediaPipe in
# UseSenseSDK's interface, and every Flutter and React Native app then failed
# with "Unable to find module dependency: 'MediaPipeTasksVision'".
for slice in ios-arm64 ios-arm64_x86_64-simulator; do
  for m in UseSenseSDK UseSenseAddress UseSenseAR; do
    # Import lines only: the swift-module-flags line lists a module alias for
    # every module the compiler saw, MediaPipe included, which is harmless.
    if grep -E '^(@_exported )?import .*MediaPipe' "$DIR/$m.xcframework/$slice/$m.framework/Modules/$m.swiftmodule/"*.swiftinterface >/dev/null 2>&1; then
      err "$m ($slice) imports MediaPipe in its public interface"
    fi
  done
done
probe="$(mktemp -d)"
printf 'import UseSenseSDK\nimport UseSenseAddress\nimport UseSenseAR\nlet v = UseSense.version\n' > "$probe/probe.swift"
search=()
for m in UseSenseSDK UseSenseAddress UseSenseAR; do search+=(-F "$DIR/$m.xcframework/ios-arm64"); done
if xcrun -sdk iphoneos swiftc -typecheck -target arm64-apple-ios15.0 "${search[@]}" "$probe/probe.swift" 2>"$probe/err.txt"; then
  echo "    an app can import UseSenseSDK, UseSenseAddress and UseSenseAR from the frameworks alone"
else
  cat "$probe/err.txt" >&2
  err "an app cannot import the frameworks on their own"
fi
rm -rf "$probe"

[ "$fail" -eq 0 ] || exit 1
echo "==> xcframeworks verified ($VERSION)"
