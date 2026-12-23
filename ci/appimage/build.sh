#!/usr/bin/env bash
# Run in the builder with the repository mounted read-only and an empty /work.
set -euo pipefail
cd "$(dirname "$0")/../.."
repo=$PWD
: "${QVRPLAY_VERSION:?Pass the host version from tools/version.py}"
recipe=$repo/ci/appimage
work=/work
qt=$work/qt
jobs=${JOBS:-$(nproc)}
export CARGO_TARGET_DIR=$work/target
export CARGO_HOME=$work/cargo
export HOME=$work
export LANG=C.UTF-8
mkdir -p "$qt" "$work/deps" "$work/out" "$CARGO_HOME"
(
    cd "$work/deps"
    while read -r hash file url; do
        if [[ ! -s $file ]]; then
            curl --fail --location --silent --show-error --retry 3 --proto '=https' "$url" -o "$file.part"
            mv "$file.part" "$file"
        fi
        echo "$hash  $file" | sha256sum --check
    done < "$recipe/sources.txt"
)
if [[ ! -e $qt/.ready ]]; then
    for module in qtbase qtsvg qtdeclarative qtwayland qtmultimedia icu; do
        dir=$qt
        [[ $module != icu ]] || dir=$qt/lib
        7zz x -y '-x!lib/*.so' '-x!lib/libav*.so*' '-x!lib/libsw*.so*' -o"$dir" "$work/deps/$module.7z" >/dev/null
    done
    # Avoid extracting chained SDK symlinks. Link directly to each real file.
    for lib in "$qt"/lib/libQt6*.so.6.12.1; do
        ln -sfn "$(basename "$lib")" "${lib%.6.12.1}"
    done
    sed -i "s|^prefix=.*|prefix=$qt|" "$qt"/lib/pkgconfig/*.pc
    printf '[Paths]\nPrefix=..\n' > "$qt/bin/qt.conf"
    touch "$qt/.ready"
fi
# Build the matching FFmpeg 9.0 ABI with VA-API and VDPAU. Only install
# codecs, containers and parsers used by the viewer and offline demo.
ff=$work/ffmpeg
if [[ ! -e $ff/.ready ]]; then
    mkdir -p "$ff/src"
    tar -xf "$work/deps/ffmpeg.tar.xz" -C "$ff/src" --strip-components=1
    (
        cd "$ff/src"
        ./configure --prefix="$ff" --disable-programs --disable-doc --disable-debug \
          --disable-static --enable-shared --disable-autodetect --disable-network \
          --disable-everything --enable-pic --enable-vaapi --enable-vdpau --enable-libdrm \
          --enable-decoder=h264,hevc --enable-parser=h264,hevc \
          --enable-hwaccel=h264_vaapi,hevc_vaapi,h264_vdpau,hevc_vdpau \
          --enable-muxer=mp4,mpegts --enable-demuxer=h264,hevc,mpegts \
          --enable-bsf=extract_extradata,h264_mp4toannexb,hevc_mp4toannexb
        make -j"$jobs" > "$work/ffmpeg-build.log"
        make install > "$work/ffmpeg-install.log"
    )
    touch "$ff/.ready"
fi
export PKG_CONFIG_PATH="$ff/lib/pkgconfig:$qt/lib/pkgconfig"
export LD_LIBRARY_PATH="$ff/lib:$qt/lib"
export QVRPLAY_MOC="$qt/libexec/moc"
CARGO_ENCODED_RUSTFLAGS="-Clink-args=$(pkg-config --libs Qt6Quick Qt6Widgets Qt6Multimedia libavformat libavcodec libavutil libswscale)"
export CARGO_ENCODED_RUSTFLAGS
cargo test --release --locked --quiet -j "$jobs"

cargo build --release --locked -j "$jobs"
# Fail the build if a change to the SDK silently disables texture import.
nm -DC "$CARGO_TARGET_DIR/release/qvrplay" | grep -F 'QDmaBufVideoBuffer::mapTextures'
bash "$recipe/package.sh"
