#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SOURCE_DIR="$ROOT/.build/mpv"
ENGINE_DIR="$ROOT/.build/engine"
BUILD_DIR="$ENGINE_DIR/build"
TOOLS_DIR="$ROOT/.build/build-tools"

# shellcheck source=Vendor/Dependencies.lock
source "$ROOT/Vendor/Dependencies.lock"

BREW="$(command -v brew)" || { echo "Homebrew is required" >&2; exit 1; }
UV="$(command -v uv)" || { echo "uv is required" >&2; exit 1; }
BREW_PREFIX="$("$BREW" --prefix)"
CELLAR="$("$BREW" --cellar)"

require_brew() {
    local formula="$1" expected="$2" actual
    actual="$(cd "$BREW_PREFIX/opt/$formula" 2>/dev/null && pwd -P)" || {
        echo "Missing Homebrew formula: $formula $expected" >&2
        exit 1
    }
    if [[ "$actual" != "$CELLAR/$formula/$expected" ]]; then
        echo "$formula must be $expected (active: ${actual##*/})" >&2
        exit 1
    fi
}

require_brew ffmpeg "$HOMEBREW_FFMPEG_VERSION"
require_brew libass "$HOMEBREW_LIBASS_VERSION"
require_brew libplacebo "$HOMEBREW_LIBPLACEBO_VERSION"
require_brew vulkan-headers "$HOMEBREW_VULKAN_HEADERS_VERSION"
require_brew vulkan-loader "$HOMEBREW_VULKAN_LOADER_VERSION"
require_brew molten-vk "$HOMEBREW_MOLTEN_VK_VERSION"
require_brew pkgconf "$HOMEBREW_PKGCONF_VERSION"

if [[ ! -d "$SOURCE_DIR/.git" ]]; then
    git clone --depth 1 --branch v0.42.0 "$MPV_REPOSITORY" "$SOURCE_DIR"
fi
[[ "$(git -C "$SOURCE_DIR" rev-parse HEAD)" == "$MPV_REVISION" ]] || {
    echo "Unexpected mpv revision in $SOURCE_DIR" >&2; exit 1
}

PATCH="$ROOT/Vendor/Renderer/context_mac.m"
[[ -f "$PATCH" ]] || { echo "Missing renderer patch: $PATCH" >&2; exit 1; }
BACKEND="$SOURCE_DIR/video/out/vulkan/context_mac.m"
cmp -s "$PATCH" "$BACKEND" || cp "$PATCH" "$BACKEND"

PTS_PATCH="$ROOT/Vendor/video-frame-info-pts.patch"
if git -C "$SOURCE_DIR" apply --check "$PTS_PATCH" 2>/dev/null; then
    git -C "$SOURCE_DIR" apply "$PTS_PATCH"
elif ! git -C "$SOURCE_DIR" apply --reverse --check "$PTS_PATCH" 2>/dev/null; then
    echo "Cannot apply mpv frame timestamp patch: $PTS_PATCH" >&2
    exit 1
fi

if [[ ! -x "$TOOLS_DIR/bin/meson" ]]; then
    "$UV" venv "$TOOLS_DIR"
fi
"$UV" pip install --python "$TOOLS_DIR/bin/python" \
    "meson==$MESON_VERSION" "ninja==$NINJA_VERSION"
export PATH="$TOOLS_DIR/bin:$BREW_PREFIX/opt/pkgconf/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export PKG_CONFIG_PATH="$BREW_PREFIX/opt/ffmpeg/lib/pkgconfig:$BREW_PREFIX/opt/libass/lib/pkgconfig:$BREW_PREFIX/opt/libplacebo/lib/pkgconfig:$BREW_PREFIX/opt/vulkan-loader/lib/pkgconfig:$BREW_PREFIX/lib/pkgconfig:$BREW_PREFIX/share/pkgconfig"
export SOURCE_DATE_EPOCH="$(git -C "$SOURCE_DIR" show -s --format=%ct "$MPV_REVISION")"
export ZERO_AR_DATE=1

mkdir -p "$ENGINE_DIR"
setup=()
if [[ -f "$BUILD_DIR/build.ninja" ]]; then setup=(--reconfigure); fi
meson setup ${setup[@]+"${setup[@]}"} "$BUILD_DIR" "$SOURCE_DIR" \
    --default-library=shared \
    --buildtype=release \
    --prefix="$ENGINE_DIR" \
    -Dobjc_args="-I$ROOT/App" \
    -Dc_args="-I$ROOT/App" \
    -Dbuild-date=false \
    -Dcplayer=false \
    -Dlibmpv=true \
    -Dtests=false \
    -Dfuzzers=false \
    -Dcocoa=enabled \
    -Dswift-build=enabled \
    -Dvulkan=enabled \
    -Dvideotoolbox-pl=enabled \
    -Dcoreaudio=enabled \
    -Dlibcurl=disabled \
    -Diconv=enabled \
    -Dzlib=enabled \
    -Dgl=disabled \
    -Dgl-cocoa=disabled \
    -Dplain-gl=disabled \
    -Dvideotoolbox-gl=disabled \
    -Dmacos-cocoa-cb=disabled \
    -Dmacos-media-player=disabled \
    -Dmacos-touchbar=disabled \
    -Daudiounit=disabled \
    -Davfoundation=disabled \
    -Dcplugins=disabled \
    -Dlua=disabled \
    -Djavascript=disabled \
    -Dmanpage-build=disabled \
    -Dhtml-build=disabled \
    -Dpdf-build=disabled \
    -Dcaca=disabled \
    -Dcdda=disabled \
    -Ddvbin=disabled \
    -Ddvda=disabled \
    -Ddvdnav=disabled \
    -Djpeg=disabled \
    -Dlcms2=disabled \
    -Dlibarchive=disabled \
    -Dlibavdevice=disabled \
    -Dlibbluray=disabled \
    -Drubberband=disabled \
    -Dsdl2-audio=disabled \
    -Dsdl2-gamepad=disabled \
    -Dsdl2-video=disabled \
    -Dshaderc=disabled \
    -Dsixel=disabled \
    -Dspirv-cross=disabled \
    -Dsubrandr=disabled \
    -Duchardet=disabled \
    -Dvapoursynth=disabled \
    -Dzimg=disabled

ninja -C "$BUILD_DIR" --quiet
cp "$BUILD_DIR/libmpv.dylib" "$ENGINE_DIR/libmpv.dylib"
install_name_tool -id @rpath/libmpv.dylib "$ENGINE_DIR/libmpv.dylib"

echo "Built $ENGINE_DIR/libmpv.dylib"
