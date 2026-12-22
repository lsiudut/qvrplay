#!/bin/sh
set -eu
mkdir -p target/benchmark
for size in 3840x2160 3072x2048; do
    ffmpeg -hide_banner -loglevel error -y -f lavfi -i "testsrc2=size=$size:rate=20" \
      -t 14 -c:v libx265 -preset ultrafast -crf 30 -g 40 \
      -x265-params 'pools=6:log-level=error' -an -f mpegts "target/benchmark/$size.ts"
done
