#!/bin/sh
# Xcode build phase "Embed shim": builds dualcontrol-shim from the Swift package (the same product CI builds and
# tests) and signs it into Contents/Helpers, before Xcode signs the app around it.
#
# It is built with `swift build`, not as an Xcode package dependency: Xcode turns package targets that two binaries
# link into frameworks, and an ad-hoc signed app cannot load those under the hardened runtime. This way the shim
# stays one self-contained binary, like the app.
set -eu

case "$CONFIGURATION" in
Debug) config=debug ;;
*) config=release ;;
esac
package="$SRCROOT/.."
scratch="$DERIVED_FILE_DIR/shim-build"
helpers="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers"

# Xcode's environment (SDK, toolchain and build settings) is not meant for SwiftPM; build with a minimal one.
build() {
    env -i PATH=/usr/bin:/bin HOME="$HOME" TMPDIR="${TMPDIR:-/tmp}" DEVELOPER_DIR="$DEVELOPER_DIR" \
        /usr/bin/xcrun swift build --package-path "$package" --scratch-path "$scratch" \
        --configuration "$config" --arch arm64 --product dualcontrol-shim "$@"
}
build
bin="$(build --show-bin-path)"

mkdir -p "$helpers"
install -m 0755 "$bin/dualcontrol-shim" "$helpers/dualcontrol-shim"

if [ "${CODE_SIGNING_ALLOWED:-YES}" = YES ] && [ -n "${EXPANDED_CODE_SIGN_IDENTITY:-}" ]; then
    # Hardened runtime and no entitlements, like the app. The identifier follows the app's bundle id. A secure
    # timestamp for a real identity (notarisation needs it); an ad-hoc signature ("-") cannot have one.
    timestamp=--timestamp
    [ "$EXPANDED_CODE_SIGN_IDENTITY" != - ] || timestamp=--timestamp=none
    /usr/bin/codesign --force --sign "$EXPANDED_CODE_SIGN_IDENTITY" --options runtime "$timestamp" \
        --identifier "$PRODUCT_BUNDLE_IDENTIFIER.shim" "$helpers/dualcontrol-shim"
fi
