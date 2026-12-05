#!/bin/sh
# Xcode build phase "Embed tmux": builds the shared terminal's tmux from pinned source tarballs and signs it into
# Contents/Helpers, before Xcode signs the app around it (D17). The app runs only this tmux, so it needs no Homebrew.
#
# Every tarball is checked against the SHA-256 pinned here before anything in it runs. libevent and jemalloc are
# linked statically (tmux asks for jemalloc on macOS: macOS calloc(3) appears not to always zero memory); ncurses
# is the system's (/usr/lib, part of macOS). The build runs with a minimal environment, so
# nothing from Homebrew (pkg-config, headers, libraries) can end up in it. The result is cached by the pins, so a
# rebuild of the app does not rebuild tmux.
#
# Outside Xcode: `App/embed-tmux.sh <output folder>` builds and leaves an unsigned tmux there.
set -eu

# Pinned versions. tools/check-bundled-versions.sh compares them with upstream.
TMUX_VERSION=3.8
TMUX_SHA256=e79c699c7e949dccd0a4a125e17b8d1261e311b16979dbc8eb34542f3966d82e
TMUX_URL="https://github.com/tmux/tmux/releases/download/$TMUX_VERSION/tmux-$TMUX_VERSION.tar.gz"
LIBEVENT_VERSION=2.1.13-stable
LIBEVENT_SHA256=f7e9383b8c0baa81b687e5b5eecc01beefaf1b19b64151d95ed61647fe7a315c
LIBEVENT_URL="https://github.com/libevent/libevent/releases/download/release-$LIBEVENT_VERSION/libevent-$LIBEVENT_VERSION.tar.gz"
JEMALLOC_VERSION=5.4.0
JEMALLOC_SHA256=200776fac271093e7c2f21edd6d62657ecd2be578d9328633f2a86bfa6ef4f1d
JEMALLOC_URL="https://github.com/jemalloc/jemalloc/releases/download/$JEMALLOC_VERSION/jemalloc-$JEMALLOC_VERSION.tar.bz2"

if [ $# -eq 1 ]; then
    helpers="$1"
    licenses="$1/Licenses"
    work="${TMPDIR:-/tmp}/dc-tmux-build"
    deployment=26.0
else
    helpers="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers"
    licenses="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/Licenses"
    work="$DERIVED_FILE_DIR/tmux-build"
    deployment="$MACOSX_DEPLOYMENT_TARGET"
fi
cache="$work/tmux-$TMUX_VERSION-libevent-$LIBEVENT_VERSION-jemalloc-$JEMALLOC_VERSION-macos$deployment"

# Downloads $2 to $3 unless it is there, and stops unless its SHA-256 is $1.
fetch() {
    if [ ! -f "$3" ]; then
        /usr/bin/curl --fail --silent --show-error --location --proto '=https' --tlsv1.2 -o "$3.part" "$2"
        mv "$3.part" "$3"
    fi
    actual="$(/usr/bin/shasum -a 256 "$3" | /usr/bin/cut -d ' ' -f 1)"
    if [ "$actual" != "$1" ]; then
        rm -f "$3"
        echo "error: $3 has SHA-256 $actual, expected $1" >&2
        exit 1
    fi
}

# A clean environment: system tools only, arm64, the app's deployment target, no pkg-config.
build_env() {
    env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin HOME="$HOME" TMPDIR="${TMPDIR:-/tmp}" \
        ${DEVELOPER_DIR:+DEVELOPER_DIR="$DEVELOPER_DIR"} PKG_CONFIG=/usr/bin/false \
        CC="/usr/bin/xcrun clang" CFLAGS="-arch arm64 -mmacosx-version-min=$deployment -O2" \
        LDFLAGS="-arch arm64 -mmacosx-version-min=$deployment" "$@"
}

if [ ! -x "$cache/bin/tmux" ]; then
    rm -rf "$cache"
    mkdir -p "$work" "$cache/src"
    fetch "$LIBEVENT_SHA256" "$LIBEVENT_URL" "$work/libevent-$LIBEVENT_VERSION.tar.gz"
    fetch "$JEMALLOC_SHA256" "$JEMALLOC_URL" "$work/jemalloc-$JEMALLOC_VERSION.tar.bz2"
    fetch "$TMUX_SHA256" "$TMUX_URL" "$work/tmux-$TMUX_VERSION.tar.gz"
    /usr/bin/tar -x -f "$work/libevent-$LIBEVENT_VERSION.tar.gz" -C "$cache/src"
    /usr/bin/tar -x -f "$work/jemalloc-$JEMALLOC_VERSION.tar.bz2" -C "$cache/src"
    /usr/bin/tar -x -f "$work/tmux-$TMUX_VERSION.tar.gz" -C "$cache/src"

    (cd "$cache/src/libevent-$LIBEVENT_VERSION" && build_env ./configure --prefix="$cache/libevent" \
        --disable-shared --enable-static --disable-openssl --disable-mbedtls --disable-samples \
        --disable-libevent-regress --disable-debug-mode --disable-dependency-tracking >"$cache/libevent.log" 2>&1 &&
        build_env make -j 8 install >>"$cache/libevent.log" 2>&1) ||
        {
            tail -40 "$cache/libevent.log" >&2
            exit 1
        }

    (cd "$cache/src/jemalloc-$JEMALLOC_VERSION" && build_env ./configure --prefix="$cache/jemalloc" \
        --disable-shared --enable-static --disable-cxx --disable-doc >"$cache/jemalloc.log" 2>&1 &&
        build_env make -j 8 install_lib_static install_include >>"$cache/jemalloc.log" 2>&1) ||
        {
            tail -40 "$cache/jemalloc.log" >&2
            exit 1
        }

    # force_load: jemalloc replaces malloc through a constructor that nothing references by name.
    (cd "$cache/src/tmux-$TMUX_VERSION" && build_env \
        LIBEVENT_CORE_CFLAGS="-I$cache/libevent/include" LIBEVENT_CORE_LIBS="$cache/libevent/lib/libevent_core.a" \
        LIBEVENT_CFLAGS="-I$cache/libevent/include" LIBEVENT_LIBS="$cache/libevent/lib/libevent_core.a" \
        LIBTINFO_CFLAGS="" LIBTINFO_LIBS="-lncurses" JEMALLOC_CFLAGS="-I$cache/jemalloc/include" \
        JEMALLOC_LIBS="-Wl,-force_load,$cache/jemalloc/lib/libjemalloc.a" \
        ./configure --prefix="$cache" --enable-jemalloc --disable-utf8proc --disable-dependency-tracking >"$cache/tmux.log" 2>&1 &&
        build_env make -j 8 install >>"$cache/tmux.log" 2>&1) ||
        {
            tail -40 "$cache/tmux.log" >&2
            exit 1
        }

    # Nothing but system libraries: a Homebrew library here would make the agent's terminal depend on it.
    if /usr/bin/otool -L "$cache/bin/tmux" | /usr/bin/tail -n +2 | /usr/bin/grep -v -E '^[[:space:]]+/usr/lib/'; then
        echo "error: tmux links a library outside /usr/lib" >&2
        rm -f "$cache/bin/tmux"
        exit 1
    fi
fi

mkdir -p "$helpers" "$licenses"
install -m 0755 "$cache/bin/tmux" "$helpers/tmux"
# The licences, unchanged, next to the program (NOTICE lists them too).
install -m 0644 "$cache/src/tmux-$TMUX_VERSION/COPYING" "$licenses/tmux-COPYING"
install -m 0644 "$cache/src/libevent-$LIBEVENT_VERSION/LICENSE" "$licenses/libevent-LICENSE"
install -m 0644 "$cache/src/jemalloc-$JEMALLOC_VERSION/COPYING" "$licenses/jemalloc-COPYING"
# Sparkle's (D21), committed unchanged from the pinned release: Xcode embeds the framework, but not its licence.
install -m 0644 "$(dirname "$0")/Licenses/Sparkle-LICENSE" "$licenses/Sparkle-LICENSE"

if [ $# -eq 0 ] && [ "${CODE_SIGNING_ALLOWED:-YES}" = YES ] && [ -n "${EXPANDED_CODE_SIGN_IDENTITY:-}" ]; then
    # Hardened runtime and no entitlements, like the shim; a secure timestamp unless ad-hoc, as there.
    timestamp=--timestamp
    [ "$EXPANDED_CODE_SIGN_IDENTITY" != - ] || timestamp=--timestamp=none
    /usr/bin/codesign --force --sign "$EXPANDED_CODE_SIGN_IDENTITY" --options runtime "$timestamp" \
        --identifier "$PRODUCT_BUNDLE_IDENTIFIER.tmux" "$helpers/tmux"
fi
