#!/bin/bash
# Cross-build on Arch Linux. Keep dependencies and build products out of Git.
set -eu
cd "$(dirname "$0")/.."
project=$PWD
target=x86_64-pc-windows-gnu
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$project/target}"
dir="$CARGO_TARGET_DIR/windows"
export QVRPLAY_QT_DIR="$dir/sdk/qt"
export QVRPLAY_FFMPEG_DIR="$dir/ffmpeg"
export CARGO_TARGET_X86_64_PC_WINDOWS_GNU_LINKER=x86_64-w64-mingw32-gcc
export QVRPLAY_NOTICES="$dir/notices"
mkdir -p "$dir"
if [ ! -f "$dir/sdk/.complete" ]; then
    sh packaging/windows-qt.sh "$dir/sdk"
    touch "$dir/sdk/.complete"
fi
if [ ! -f "$dir/ffmpeg/.complete" ] || [ "$project/packaging/windows-ffmpeg.sh" -nt "$dir/ffmpeg/.complete" ]; then
    (
        cd "$dir"
        curl -fsSL --retry 3 https://ffmpeg.org/releases/ffmpeg-9.1.tar.xz -o ffmpeg-9.1.tar.xz
        echo '1a4d394ae63d190a526cd052eb4415c156b5c5e2df37efab41a7de0b8fde2433  ffmpeg-9.1.tar.xz' | sha256sum -c -
        tar xf ffmpeg-9.1.tar.xz
        cd ffmpeg-9.1
        if [ -f ffbuild/config.mak ]; then make distclean; fi
        sh "$project/packaging/windows-ffmpeg.sh" "$QVRPLAY_FFMPEG_DIR"
        touch "$QVRPLAY_FFMPEG_DIR/.complete"
    )
fi
# Keep inference optional at runtime, but include a verified CPU build in the ZIP.
ort=onnxruntime-win-x64-1.32.0
export QVRPLAY_ORT_ZIP="$dir/$ort.zip"
if [ ! -f "$QVRPLAY_ORT_ZIP" ]; then
    curl -fsSL --retry 3 "https://github.com/microsoft/onnxruntime/releases/download/v1.32.0/$ort.zip" -o "$QVRPLAY_ORT_ZIP.part"
    mv "$QVRPLAY_ORT_ZIP.part" "$QVRPLAY_ORT_ZIP"
fi
echo "aaa1d04fcf86bd31e84b90bc0cbde80e632bd0720dcc5d8ba05c4fe45c09d127  $QVRPLAY_ORT_ZIP" | sha256sum -c -
QVRPLAY_VERSION=${QVRPLAY_VERSION:-$(python3 tools/version.py)}
export QVRPLAY_VERSION
cargo build --release --locked --target "$target"
mkdir -p "$QVRPLAY_NOTICES"
cp "$dir/ffmpeg-9.1/COPYING.LGPLv2.1" "$QVRPLAY_NOTICES/"
cp "$QVRPLAY_QT_DIR"/sbom/qt{base,declarative,multimedia}-6.12.1.spdx.json "$QVRPLAY_NOTICES/"
cp /usr/share/licenses/qt6-base/{GPL-3.0-only,LGPL-3.0-only}.txt "$QVRPLAY_NOTICES/"
cp /usr/share/licenses/gcc/RUNTIME.LIBRARY.EXCEPTION "$QVRPLAY_NOTICES/"
cp "${QVRPLAY_MINGW_LICENSE_DIR:-/usr/share/licenses/mingw-w64-winpthreads}"/COPYING*.txt "$QVRPLAY_NOTICES/"
out="$dir/QVRPlay-$QVRPLAY_VERSION-win64"
python3 packaging/windows.py "$CARGO_TARGET_DIR/$target/release/qvrplay.exe" "$out"
echo "Created $out.zip"
