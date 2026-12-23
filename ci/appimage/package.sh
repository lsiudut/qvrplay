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
mkdir "$usr/plugins/platformthemes"
cp "$qt/plugins/platformthemes/libqxdgdesktopportal.so" "$usr/plugins/platformthemes/"
cp "$qt"/plugins/platforms/libq{xcb,wayland,offscreen}.so "$usr/plugins/platforms/"
python3 "$recipe/bundle.py" "$usr"
mkdir "$usr/lib/va" "$usr/lib/vdpau"
mv "$usr"/lib/libva*.so.* "$usr/lib/va/"
mv "$usr"/lib/libvdpau.so.* "$usr/lib/vdpau/"
# Isolate the CPU runtime from the loader search path of custom providers.
mkdir "$temp/ort" "$usr/lib/onnxruntime" "$doc/onnxruntime"
tar xzf /work/deps/onnxruntime.tgz --strip-components=1 -C "$temp/ort"
cp -a "$temp"/ort/lib/libonnxruntime*.so* "$usr/lib/onnxruntime/"
cp "$temp"/ort/{LICENSE,ThirdPartyNotices.txt,VERSION_NUMBER} "$doc/onnxruntime/"
python3 "$recipe/notices.py" "$doc/crates.txt"
cp LICENSE /work/deps/{icu,runtime}-license.txt "$recipe"/sources.txt /work/ffmpeg/src/COPYING.LGPLv2.1 /usr/share/common-licenses/{LGPL-3,GPL-3} "$doc/"
cp -R "$recipe" "$qt/sbom" "$doc/"
mksquashfs "$dir" "$temp/image" -noappend -all-root -no-xattrs -no-progress -comp zstd
app="/work/out/QVRPlay-$QVRPLAY_VERSION-x86_64.AppImage"
cat /work/deps/runtime-20251108 "$temp/image" > "$app"
chmod +x "$app"

# Locate the Rust test executable while the SDK is still configured.
test_bin=$(cargo test --locked --release \
    --bin qvrplay --no-run --message-format=json | python3 -c '
import json, sys
for obj in map(json.loads, sys.stdin):
    if obj.get("executable") and obj["target"]["name"] == "qvrplay":
        print(obj["executable"])')

# Exercise the packaged payload without FUSE or the SDK search paths.
cd "$temp"
unset LD_LIBRARY_PATH PKG_CONFIG_PATH QVRPLAY_MOC
"$app" --appimage-extract >/dev/null
test "$(./squashfs-root/AppRun --version)" = "QVR Play $QVRPLAY_VERSION"
export QT_QPA_PLATFORM=offscreen QT_QUICK_BACKEND=software QVRPLAY_SOFTWARE=1
status=0
timeout 10 ./squashfs-root/AppRun --demo --debug >demo.log 2>&1 || status=$?
if [[ $status != 124 ]] || [[ $(grep -oE 'video delivery job=[0-9]+' qvrplay.log | sort -u | wc -l) -lt 4 ]]; then
    tail -n 30 demo.log qvrplay.log
    exit 1
fi
echo 'Four demo streams delivered frames'
# Run the Rust runtime test through the extracted launcher. Only replace
# the executable in the disposable test copy after checking playback.
cp "$test_bin" squashfs-root/usr/bin/qvrplay
unset ORT_DYLIB_PATH
./squashfs-root/AppRun --ignored --exact detection::tests::bundled_runtime | tee runtime.log
grep -F 'detection::tests::bundled_runtime ... ok' runtime.log
if [[ -n ${QVRPLAY_TEST_MODEL:-} ]]; then
    ./squashfs-root/AppRun --ignored --exact detection::tests::reopen_and_run_model
fi
cd /work/out
sha256sum "${app##*/}" | tee SHA256SUMS
