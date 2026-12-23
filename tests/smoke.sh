#!/bin/sh
set -eu
dir=$(mktemp -d)
export QT_QPA_PLATFORM="${QVRPLAY_SMOKE_PLATFORM:-offscreen:configfile=tests/screen.json}"
export QT_FORCE_STDERR_LOGGING=1 QT_QUICK_BACKEND=software QVRPLAY_SMOKE_DIR="$dir"
echo "Smoke test output in $dir"
printf '[General]\nmaximized=true\nnormal=@Rect(20 30 1200 730)\n' > "$dir/window.ini"
cargo build --features smoke
# Keep the player independent of tools on PATH. Only the test uses ffprobe.
timeout 25 env PATH="$dir" target/debug/qvrplay --demo
test -s "$dir/live.png" && test -s "$dir/replay.png"
test "$(ffprobe -v error -show_entries stream=codec_name,duration -of csv=p=0 "$dir/clip.mp4")" = h264,5.000000
test -s "$dir/alerts.png" && test -s "$dir/downloads.png"
test ! -e "$dir/running.mp4" && test ! -e "$dir/queued.mp4"
test -z "$(find "$dir" -name '.tmp*' -print)"
grep -qx 'maximized=true' "$dir/window.ini"
grep -Eq '^normal=@Rect\(-?[0-9]+ -?[0-9]+ 1160 700\)$' "$dir/window.ini"
