#!/bin/sh
set -eu
dir=$(mktemp -d "${TMPDIR:-/tmp}/.qvrplay smoke.XXXXXXXX")
export QT_QPA_PLATFORM="${QVRPLAY_SMOKE_PLATFORM:-offscreen:configfile=tests/screen.json}"
export QT_FORCE_STDERR_LOGGING=1 QT_QUICK_BACKEND=software QVRPLAY_SMOKE_DIR="$dir"
echo "Smoke test output in $dir"
printf '[General]\nmaximized=true\nnormal=@Rect(20 30 1200 730)\n' > "$dir/window.ini"
printf '%s\n' '{"at":"2026-01-01T10:00:00.000Z","area":"Snapshot","text":"Snapshot saved","error":false}' > "$dir/notifications.log"
cargo build --features smoke
# Keep the player independent of tools on PATH. Only the test uses ffprobe.
timeout 65 env PATH="$dir" target/debug/qvrplay --demo
for image in live replay alerts downloads calendar settings login-pl settings-pl overview appearance appearance-dark logs-only notifications login-notifications; do
    test -s "$dir/$image.png"
done
test "$(ffprobe -v error -show_entries stream=codec_name,duration -of csv=p=0 "$dir/clip.mp4")" = h264,5.000000
test "$(ffprobe -v error -show_entries stream=codec_name,width,height -of csv=p=0 "$dir"/QVR-1-*.png)" = png,480,270
grep -q '"snapshot_dir":' "$dir/settings.json"
set -- "$dir"/QVR-2-*.png
test "$#" = 2
cmp "$1" "$2"
test ! -e "$dir/running.mp4" && test ! -e "$dir/queued.mp4"
test -z "$(find "$dir" -name '.tmp*' -print)"
grep -qx 'maximized=true' "$dir/window.ini"
grep -Eq '^normal=@Rect\(-?[0-9]+ -?[0-9]+ 1160 700\)$' "$dir/window.ini"
grep -q '"parallel": 2' "$dir/settings.json"
grep -q '"hardware": true' "$dir/settings.json"
grep -q '"keep_streams": true' "$dir/settings.json"
grep -q '"theme": "light"' "$dir/settings.json"
grep -q '"accent": "violet"' "$dir/settings.json"
grep -q '"animations": false' "$dir/settings.json"
grep -q '"show_timestamp": true' "$dir/settings.json"
grep -q '"show_bitrate": true' "$dir/settings.json"
grep -q '"yolo_confidence": 65' "$dir/settings.json"
grep -q 'Cannot open the YOLO model' "$dir/notifications.log"
grep -q 'Login rejected' "$dir/notifications.log"
! grep -Eq 'missing.onnx|demo.invalid|rejected.invalid' "$dir/notifications.log" || exit 1
grep -q '"yolo_hardware": true' "$dir/settings.json"
