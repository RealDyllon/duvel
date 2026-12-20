#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$1")" && pwd)"
app="$root/Duvel.app"
# Smoke builds receive only locally generated test patterns. No personal media.
ffmpeg -nostdin -loglevel error -y -f lavfi -i 'testsrc2=size=3840x2160:rate=24,format=p010le' \
    -t 2 -c:v hevc_videotoolbox -profile:v main10 -b:v 28M -tag:v hvc1 \
    -colorspace bt2020nc -color_trc smpte2084 -color_primaries bt2020 "$root/pattern.mov"
ffmpeg -nostdin -loglevel error -y -stream_loop 9 -i "$root/pattern.mov" -c copy \
    -bsf:v hevc_metadata=colour_primaries=9:transfer_characteristics=16:matrix_coefficients=9 \
    -color_primaries bt2020 -color_trc smpte2084 -colorspace bt2020nc -movflags +write_colr "$root/PQ test.mov"
ffmpeg -nostdin -loglevel error -y -f lavfi -i 'smptebars=size=1280x720:rate=24' \
    -t 12 -c:v h264_videotoolbox -colorspace bt709 -color_trc bt709 -color_primaries bt709 "$root/SDR.mov"
# Remux generated SDR video into MKV and add intentionally quiet generated AAC.
ffmpeg -nostdin -loglevel error -y -i "$root/SDR.mov" \
    -f lavfi -i 'sine=frequency=440:sample_rate=48000,volume=0.001' \
    -t 8 -map 0:v:0 -map 1:a:0 -c:v copy -c:a aac -b:a 64k -shortest "$root/local test.mkv"
ffprobe -v error -select_streams v:0 -show_entries stream=codec_name,profile,width,height,pix_fmt,color_transfer,color_primaries "$root/PQ test.mov"
ffprobe -v error -show_entries stream=codec_type,codec_name "$root/local test.mkv"
cd "$root"
fixture=()
if [[ -n ${DUVEL_DV5:-} ]]; then
    fixture=("DUVEL_DV5=$DUVEL_DV5")
fi
# No developer paths, driver hints, DYLD overrides or inherited mpv options.
env -i HOME="$HOME" PATH=/usr/bin:/bin:/usr/sbin:/sbin TMPDIR="${TMPDIR:-/tmp}" \
    ${fixture[@]+"${fixture[@]}"} \
    "$app/Contents/MacOS/Duvel" "$root/PQ test.mov" | tee playback.log
grep -Eq 'drawable presentedTime=[1-9]' playback.log
grep -q '^PASS: playback' playback.log
