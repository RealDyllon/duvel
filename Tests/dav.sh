#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$1")" && pwd)"
app="$root/Duvel.app"
fixture="$(mktemp -d "$root/dav-fixtures.XXXXXX")"
trap 'rm -rf "$fixture"' EXIT
mkdir -p "$fixture/home" "$fixture/tmp"
for item in one two; do
    ffmpeg -nostdin -loglevel error -y -f lavfi \
        -i "testsrc2=size=320x180:rate=24" -t 1 -c:v libx264 -pix_fmt yuv420p \
        -movflags +faststart "$fixture/$item.mp4"
done
cd "$root"
set +e
output="$(env -i HOME="$fixture/home" PATH=/usr/bin:/bin:/usr/sbin:/sbin \
    TMPDIR="$fixture/tmp" DUVEL_DAV_TEST_ROOT="$fixture" \
    "$app/Contents/MacOS/Duvel" 2>&1)"
status=$?
set -e
proof() {
    if ! printf '%s\n' "$output" | grep -x "$1"; then
        printf '%s\n' "$output" | grep -E '^(STAGE|PASS|FAIL): dav [A-Za-z0-9 -]+$' || true
        printf 'FAIL: dav missing proof (%s)\n' "$1" >&2
        return 1
    fi
}
proof 'PASS: dav controlled protocol parser and store'
proof 'PASS: dav navigation'
proof 'PASS: dav native sidebar'
proof 'PASS: dav remote queue'
proof 'PASS: dav visual evidence'
if [[ $status -ne 0 ]]; then
    printf '%s\n' "$output" | grep -E '^FAIL: dav [A-Za-z0-9 -]+$' || true
    printf 'FAIL: dav application exited %d\n' "$status" >&2
    exit "$status"
fi
[[ -s dav-browser.png ]] || { echo 'FAIL: dav missing visual evidence' >&2; exit 1; }
