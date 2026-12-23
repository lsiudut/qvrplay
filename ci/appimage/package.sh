#!/usr/bin/env bash
set -euo pipefail
recipe=$PWD/ci/appimage
qt=/work/qt
temp=$(mktemp -d /work/bundle.XXXXXX)
trap 'rm -rf "$temp"' EXIT
dir=$temp/AppDir
usr=$dir/usr
doc=$usr/share/doc/qvrplay
mkdir -p "$usr"/{bin,lib,plugins/platforms,qml} "$doc"
install -m755 "$CARGO_TARGET_DIR/release/qvrplay" "$usr/bin/"
strip --strip-unneeded "$usr/bin/qvrplay"
install -m755 "$recipe/AppRun" "$dir/"
cp "$recipe"/qvrplay.{desktop,svg} "$dir/"
ln -s qvrplay.svg "$dir/.DirIcon"
desktop-file-validate "$dir/qvrplay.desktop"
printf '[Paths]\nPrefix=..\nPlugins=plugins\nQmlImports=qml\n' > "$usr/bin/qt.conf"
cp -a "$qt"/qml/{QML,QtCore,QtQml,QtQuick,QtMultimedia,QtNetwork} "$usr/qml/"
cp -a "$qt"/plugins/{iconengines,imageformats,multimedia,platforminputcontexts,xcbglintegrations,wayland-*} "$usr/plugins/"
cp "$qt"/plugins/platforms/libq{xcb,wayland,offscreen}.so "$usr/plugins/platforms/"
python3 "$recipe/bundle.py" "$usr"
mkdir "$usr/lib/va" "$usr/lib/vdpau"
mv "$usr"/lib/libva*.so.* "$usr/lib/va/"
mv "$usr"/lib/libvdpau.so.* "$usr/lib/vdpau/"
python3 "$recipe/notices.py" "$doc/crates.txt"
cp LICENSE /work/deps/{icu,runtime}-license.txt "$recipe"/sources.txt /work/ffmpeg/src/COPYING.LGPLv2.1 /usr/share/common-licenses/{LGPL-3,GPL-3} "$doc/"
cp -R "$recipe" "$qt/sbom" "$doc/"
mksquashfs "$dir" "$temp/image" -noappend -all-root -no-xattrs -no-progress -comp zstd
app=/work/out/QVRPlay-x86_64.AppImage
cat /work/deps/runtime-20251108 "$temp/image" > "$app"
chmod +x "$app"

# Exercise the packaged payload without FUSE or the SDK search paths.
cd "$temp"
unset LD_LIBRARY_PATH PKG_CONFIG_PATH QVRPLAY_MOC
"$app" --appimage-extract >/dev/null
export QT_QPA_PLATFORM=offscreen QT_QUICK_BACKEND=software QVRPLAY_SOFTWARE=1
status=0
timeout 10 ./squashfs-root/AppRun --demo --debug >demo.log 2>&1 || status=$?
if [[ $status != 124 ]] || [[ $(grep -oE 'video delivery job=[0-9]+' qvrplay.log | sort -u | wc -l) -lt 4 ]]; then
    tail -n 30 demo.log qvrplay.log
    exit 1
fi
echo 'Four demo streams delivered frames'
cd /work/out
sha256sum QVRPlay-x86_64.AppImage | tee SHA256SUMS
