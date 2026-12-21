#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
export MACOSX_DEPLOYMENT_TARGET=15.0
out=.build
extra=()
case ${1:-} in
    --smoke) out=.build/Smoke; extra=(-D SMOKE Tests/PlaybackSmoke.swift) ;;
    --direct-smoke) out=.build/DirectSmoke; extra=(-D DIRECT_SMOKE Tests/DirectTransportTests.swift Tests/DirectAppSmoke.swift) ;;
    --dav-smoke) out=.build/DAVSmoke; extra=(-D DAV_SMOKE Tests/DAVTests.swift Tests/DAVAppSmoke.swift) ;;
    '') ;;
    *) echo 'Usage: ./build.sh [--smoke|--direct-smoke|--dav-smoke]' >&2; exit 2 ;;
esac
bash Vendor/build-engine.sh
mkdir -p "$out"
stage="$(mktemp -d "$out/.Duvel.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
app="$stage/Duvel.app"
# Only package explicitly selected sources and build products.
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$out/apple"
cp App/Info.plist "$app/Contents/"
cp App/Duvel.icns "$app/Contents/Resources/"
/usr/bin/plutil -lint "$app/Contents/Info.plist"
brew_prefix="$(brew --prefix)"
pkg_config="$brew_prefix/opt/pkgconf/bin/pkg-config"
export PKG_CONFIG_PATH="$brew_prefix/opt/ffmpeg/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
ffmpeg_packages=(libavformat libavcodec libavutil libswresample)
read -r -a ffmpeg_cflags <<< "$("$pkg_config" --cflags "${ffmpeg_packages[@]}")"
read -r -a ffmpeg_libs <<< "$("$pkg_config" --libs "${ffmpeg_packages[@]}")"
apple_objects=()
for source in Vendor/Apple/*.m; do
    object="$out/apple/$(basename "${source%.m}").o"
    xcrun clang -arch arm64 -target arm64-apple-macosx15.0 -O -fobjc-arc -fmodules \
        -I App "${ffmpeg_cflags[@]}" -c "$source" -o "$object"
    apple_objects+=("$object")
done
xcrun swiftc -target arm64-apple-macosx15.0 -swift-version 5 -O -parse-as-library \
    -module-name Duvel -import-objc-header App/Bridge.h -I .build/mpv/include \
    App/*.swift Engine/*.swift ${extra[@]+"${extra[@]}"} "${apple_objects[@]}" \
    .build/engine/libmpv.dylib "${ffmpeg_libs[@]}" \
    -framework AVFoundation -framework CoreMedia -framework CoreVideo -framework CoreAudio \
    -Xlinker -headerpad_max_install_names -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
    -o "$app/Contents/MacOS/Duvel"
bash Vendor/bundle.sh "$app" .build/engine/libmpv.dylib
codesign --verify --deep --strict "$app"
if [[ -e "$out/Duvel.app" ]]; then
    python3 - "$app" "$out/Duvel.app" <<'PY'
import ctypes
import os
import sys

libc = ctypes.CDLL(None, use_errno=True)
libc.renamex_np.argtypes = (ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint)
libc.renamex_np.restype = ctypes.c_int
if libc.renamex_np(os.fsencode(sys.argv[1]), os.fsencode(sys.argv[2]), 0x2):
    error = ctypes.get_errno()
    raise OSError(error, os.strerror(error))
PY
else
    mv "$app" "$out/Duvel.app"
fi
app="$out/Duvel.app"
trap - EXIT
rm -rf "$stage"
if [[ ${1:-} == --smoke ]]; then
    bash Tests/playback.sh "$app"
elif [[ ${1:-} == --direct-smoke ]]; then
    bash Tests/direct.sh "$app"
elif [[ ${1:-} == --dav-smoke ]]; then
    bash Tests/dav.sh "$app"
else
    echo "Built $app"
fi
