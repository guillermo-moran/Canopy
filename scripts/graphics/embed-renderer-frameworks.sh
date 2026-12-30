#!/bin/sh
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
base="${CANOPY_GRAPHICS_DIR:-$root/.build/graphics}"
runtime="$base/runtime/${PLATFORM_NAME:?}"
test -d "$runtime" || exit 0
destination="${TARGET_BUILD_DIR:?}/${FRAMEWORKS_FOLDER_PATH:?}"
mkdir -p "$destination"
for name in GLESv2 EGL epoxy.0 virglrenderer.1; do
    test -f "$runtime/$name.framework/$name" || {
        echo "Missing $runtime/$name.framework. Run scripts/graphics/build-renderer-dependencies.sh $PLATFORM_NAME" >&2
        exit 1
    }
    # Old cached device frameworks may already have the right ID from
    # install_name_tool even though their original system layout is intact.
    if test "$PLATFORM_NAME" = iphoneos && test "$name" = GLESv2; then
        commands=$(xcrun otool -arch arm64 -l "$runtime/$name.framework/$name")
        if ! printf '%s\n' "$commands" | awk '
            $1 == "sectname" { section = $2 }
            $1 == "offset" && section == "__oslogstring" { logOffset = $2 }
            $1 == "cryptoff" { start = $2 }
            $1 == "cryptsize" { size = $2 }
            END { exit !(size > 0 && (!logOffset || logOffset >= start + size)) }
        '; then
            echo "error: Invalid iOS GLESv2 layout in $runtime. Rebuild with sh $root/scripts/graphics/build-renderer-dependencies.sh iphoneos" >&2
            exit 1
        fi
    fi
    rsync -a --delete "$runtime/$name.framework/" "$destination/$name.framework/"
    if test "${CODE_SIGNING_ALLOWED:-NO}" = YES; then
        codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" "$destination/$name.framework"
    fi
done
notices="${TARGET_BUILD_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}/GraphicsNotices"
mkdir -p "$notices"
cp "$runtime/REVISIONS" "$notices/"
cp "$base/sources/WebKit/Source/ThirdParty/ANGLE/LICENSE" "$notices/ANGLE.txt"
cp "$base/sources/libepoxy/COPYING" "$notices/libepoxy.txt"
cp "$base/sources/virglrenderer/COPYING" "$notices/virglrenderer.txt"
