#!/bin/zsh
# Builds, tests or installs the iPhone app.
#   Tools/ios.sh build     unsigned simulator build; prints the .app path for agent-device install
#   Tools/ios.sh test      unit tests hosted by the iPhone app on a local simulator
#   Tools/ios.sh device    signed optimized build; installs on IOS_DEVICE (name or UDID) when it is set
# Extra arguments go to xcodebuild, for example: Tools/ios.sh test -only-testing:NOOPiOSTests/GpsRouteMathTests
#
# Compiler results are cached in build/ios-cache, so a clean rebuild reuses files that did not change.
# The cache key includes paths: it helps only while the checkout stays in the same folder.
set -euo pipefail
cd "${0:A:h}/.."
mode="${1:-build}"
(( $# )) && shift
xcodegen generate --quiet
dd=build/ios
common=(-project Strand.xcodeproj -scheme NOOPiOS -derivedDataPath "$dd" -quiet
        COMPILER_INDEX_STORE_ENABLE=NO
        COMPILATION_CACHE_ENABLE_CACHING=YES COMPILATION_CACHE_CAS_PATH="$PWD/build/ios-cache")
case "$mode" in
  build)
    xcodebuild "${common[@]}" CODE_SIGNING_ALLOWED=NO -destination 'generic/platform=iOS Simulator' \
      ARCHS=arm64 ONLY_ACTIVE_ARCH=NO "$@" build
    echo "$dd/Build/Products/Debug-iphonesimulator/NOOP.app"
    ;;
  test)
    # Without the diagnostics flag, a crashed test holds the run for up to ten minutes.
    xcodebuild "${common[@]}" CODE_SIGNING_ALLOWED=NO -collect-test-diagnostics never \
      -destination "platform=iOS Simulator,name=${IOS_SIMULATOR:-iPhone 18 Pro}" "$@" test
    ;;
  device)
    # The app module compiles in parallel, and there is no dSYM. Packages keep whole-module optimization.
    # Tools/ios-ipa/build-ipa.sh stays fully optimized for distribution.
    xcodebuild "${common[@]}" -configuration Release -destination 'generic/platform=iOS' \
      -allowProvisioningUpdates SWIFT_COMPILATION_MODE=singlefile DEBUG_INFORMATION_FORMAT=dwarf "$@" build
    app="$dd/Build/Products/Release-iphoneos/NOOP.app"
    echo "$app"
    if [[ -n "${IOS_DEVICE:-}" ]]; then
      xcrun devicectl device install app --device "$IOS_DEVICE" "$app"
    fi
    ;;
  *) echo "usage: $0 [build|test|device] [xcodebuild arguments]" >&2; exit 2 ;;
esac
