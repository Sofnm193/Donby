#!/bin/bash
# Headless DONBY_CLOCK_PROBE measurement on macOS (local or GitHub Actions).
# Builds KernelRust + DonbyKernelC + scripts/clock_probe_harness.c, generates an audio-only
# 48 kHz test file, plays it through the real kernel at several rates, and classifies the
# AudioQueue sample-time semantics with scripts/clock_probe_analyze.py.
#
# Usage: scripts/clock_probe_ci.sh [rate:seconds ...]   (default: 1.0:20 2.0:20 0.5:20 1.0:10)
# Env:   DONBY_PROBE_OUT (default build_kernel/clock_probe), DONBY_DEPS_PREFIX (default brew --prefix),
#        DONBY_DEPS_RPATH (optional extra runtime search dir, e.g. the real conda-forge lib dir on x86_64)
set -euo pipefail
cd "$(dirname "$0")/.."

if [ "$(uname -s)" != "Darwin" ]; then
    echo "ERROR: clock_probe_ci.sh needs macOS (AudioQueue / VideoToolbox)." >&2
    exit 64
fi

OUT_DIR="${DONBY_PROBE_OUT:-build_kernel/clock_probe}"
if [ "$#" -gt 0 ]; then
    SEGMENTS=("$@")
else
    SEGMENTS=(1.0:20 2.0:20 0.5:20 1.0:10)
fi
for seg in "${SEGMENTS[@]}"; do
    if ! [[ "$seg" =~ ^[0-9]+(\.[0-9]+)?:[0-9]+(\.[0-9]+)?$ ]]; then
        echo "ERROR: bad segment '$seg' (expected rate:seconds)" >&2
        exit 64
    fi
done

PREFIX="${DONBY_DEPS_PREFIX:-$(brew --prefix)}"
mkdir -p "$OUT_DIR"
OUT_ABS="$(cd "$OUT_DIR" && pwd)"

echo "== build KernelRust =="
./build_kernel.sh

echo "== build harness =="
INC=(-I Sources/DonbyKernelC -I Sources/DonbyKernelC/include -I "$PREFIX/include")
LIBDIRS=(-L build_kernel -L "$PREFIX/lib")
for dep in ffmpeg libass libbluray libudfread; do
    if [ -d "$PREFIX/opt/$dep/include" ]; then INC+=(-I "$PREFIX/opt/$dep/include"); fi
    if [ -d "$PREFIX/opt/$dep/lib" ]; then LIBDIRS+=(-L "$PREFIX/opt/$dep/lib"); fi
done
# conda-forge dylibs use @rpath install names; Homebrew ones are absolute, so the rpath is harmless there.
RPATHS=(-Wl,-rpath,"$PREFIX/lib")
if [ -n "${DONBY_DEPS_RPATH:-}" ]; then RPATHS+=(-Wl,-rpath,"$DONBY_DEPS_RPATH"); fi
clang -O2 "${INC[@]}" Sources/DonbyKernelC/*.c scripts/clock_probe_harness.c \
    "${LIBDIRS[@]}" "${RPATHS[@]}" -ldonby_kernel \
    -lavformat -lavcodec -lavutil -lswresample -lswscale -lass -lbluray -ludfread -lz \
    -framework CoreFoundation -framework CoreVideo -framework CoreGraphics -framework CoreMedia \
    -framework VideoToolbox -framework AudioToolbox -framework IOSurface -framework Security \
    -o "$OUT_ABS/clock_probe_harness"

echo "== generate audio-only test file =="
CONTENT_SECS="$(python3 -c 'import sys; print(int(sum(float(r) * float(s) for r, s in (a.split(":") for a in sys.argv[1:])) + 60))' "${SEGMENTS[@]}")"
MEDIA="$OUT_ABS/probe_sine_48k.m4a"
ffmpeg -hide_banner -loglevel error -y -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=${CONTENT_SECS}" \
    -ac 2 -c:a aac -b:a 128k "$MEDIA"

echo "== run harness (${SEGMENTS[*]}) =="
LOG="$OUT_ABS/clock_probe.log"
PROBE_HOME="$(mktemp -d)"
trap 'rm -rf "$PROBE_HOME"' EXIT
set +e
DONBY_CLOCK_PROBE=1 DONBY_TEST_MUTED=1 DONBY_HOME="$PROBE_HOME" \
    "$OUT_ABS/clock_probe_harness" "$MEDIA" "${SEGMENTS[@]}" > "$LOG" 2>&1
HARNESS_RC=$?
set -e
echo "harness exit code: $HARNESS_RC"
grep -E 'DKClockProbe|DKHarness|Falling back|AudioQueueStart returned|calibrated' "$LOG" || true

echo "== analyze =="
ANALYZE_ARGS=("$LOG" --json "$OUT_ABS/clock_probe.json" --harness-rc "$HARNESS_RC")
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    ANALYZE_ARGS+=(--summary "$GITHUB_STEP_SUMMARY")
fi
set +e
python3 scripts/clock_probe_analyze.py "${ANALYZE_ARGS[@]}"
ANALYZE_RC=$?
set -e
exit "$ANALYZE_RC"
