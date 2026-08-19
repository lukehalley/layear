#!/bin/sh
# Run `swift test` for layear.
#
# On a machine with a full Xcode selected, `swift test` just works: Xcode
# ships swift-testing's Testing.framework wired into the toolchain's normal
# module/library search paths.
#
# On a Command Line Tools-only machine (no Xcode.app), the CLT package still
# carries Testing.framework and _Testing_Foundation.framework, but at
# /Library/Developer/CommandLineTools/Library/Developer/Frameworks — a
# location that isn't on swiftc's default framework search path, isn't on the
# linker's default rpath, and (since _Testing_Foundation ships without a
# Modules/ dir there) breaks the Testing+Foundation cross-import overlay if
# both are imported in the same file. Bare `swift test` fails three ways in a
# row on such a box: "no such module 'Testing'", then (once you fix the
# module search path) "no such module '_Testing_Foundation'", then (once you
# disable the cross-import) a dyld failure at runtime because the test
# binary's @rpath can't find Testing.framework.
#
# All three are fixed by flags alone — no copying frameworks into .build.

set -e

cd "$(dirname "$0")/.."

CLT_FRAMEWORKS="/Library/Developer/CommandLineTools/Library/Developer/Frameworks"

xcode_dir="$(xcode-select -p 2>/dev/null || true)"

case "$xcode_dir" in
    *.app/Contents/Developer)
        # A full Xcode is selected (e.g. CI) — its toolchain already wires up
        # swift-testing correctly, so the CLT-only workaround doesn't apply.
        exec swift test "$@"
        ;;
esac

if [ ! -d "$CLT_FRAMEWORKS" ]; then
    # Not a recognizable CLT-only layout either — fall back to plain swift
    # test and let it fail with its own error if something's really wrong.
    exec swift test "$@"
fi

exec swift test \
    -Xswiftc -F -Xswiftc "$CLT_FRAMEWORKS" \
    -Xswiftc -Xfrontend -Xswiftc -disable-cross-import-overlays \
    -Xlinker -rpath -Xlinker "$CLT_FRAMEWORKS" \
    "$@"
