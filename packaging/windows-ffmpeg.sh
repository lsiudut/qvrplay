#!/bin/sh
# Run in a clean FFmpeg 9.1 source tree with MinGW-w64 and NASM on PATH.
set -eu
prefix=${1:?Pass an absolute installation directory}
./configure --prefix="$prefix" --arch=x86_64 --target-os=mingw32 \
    --cross-prefix=x86_64-w64-mingw32- --enable-cross-compile \
    --disable-static --enable-shared --disable-debug --disable-doc \
    --disable-programs --disable-autodetect --disable-network \
    --disable-everything --enable-d3d11va \
    --enable-decoder=h264,hevc --enable-parser=h264,hevc \
    --enable-hwaccel=h264_d3d11va,h264_d3d11va2,hevc_d3d11va,hevc_d3d11va2 \
    --enable-demuxer=mpegts,h264,hevc --enable-muxer=mp4,mpegts \
    --enable-bsf=extract_extradata
make -j"${JOBS:-4}"
make install
