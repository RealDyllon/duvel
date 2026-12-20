#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$1")" && pwd)"
app="$root/Duvel.app"
# Keep application/network diagnostics out of persistent logs; publish only opaque proof lines.
set +e
output="$(env -i HOME="$HOME" PATH=/usr/bin:/bin:/usr/sbin:/sbin TMPDIR="${TMPDIR:-/tmp}" \
    "$app/Contents/MacOS/Duvel" 2>&1)"
status=$?
set -e
proof() {
    if ! printf '%s\n' "$output" | grep -x "$1"; then
        printf '%s\n' "$output" | grep -E '^FAIL: direct [A-Za-z0-9 -]+$' || true
        printf 'FAIL: direct missing proof (%s)\n' "$1" >&2
        return 1
    fi
}
proof 'PASS: direct controlled transport'
proof 'PASS: direct native menu'
proof 'PASS: direct native playback and seek'
if [[ $status -ne 0 ]]; then
    printf '%s\n' "$output" | grep -E '^FAIL: direct [A-Za-z0-9 -]+$' || true
    printf 'FAIL: direct application exited %d\n' "$status" >&2
    exit "$status"
fi
