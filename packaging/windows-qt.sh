#!/bin/sh
# Extract the Windows Qt SDK and matching C++ runtime without running an installer.
set -eu
dest=${1:?Pass a new destination directory}
mkdir -p "$dest"
cd "$dest"
base=https://download.qt.io/online/qtsdkrepository/windows_x86/desktop/qt6_6121/qt6_6121_mingw
version=6.12.1-0-202611180427
fetch() {
    curl -fsSL --retry 3 "$base/qt.qt6.6121.${1}win64_mingw/$version$2.7z" -o "$3.7z"
    echo "$4  $3.7z" | sha256sum -c -
    7z x -y -o"$5" "$3.7z" >/dev/null
}
suffix=Windows-Windows_11_24H2-Mingw-Windows-Windows_11_24H2-X86_64
fetch '' "qtbase-$suffix" qtbase 3331d18efd754166872246e04e32e25809f748a487f04cf2ca3d7d37945e21ae qt
fetch '' "qtdeclarative-$suffix" qtdeclarative e281137356b62dbb84eb8eaf52a6829a7ba16797965d89b1ac6c8586ccf41fe5 qt
fetch 'addons.qtmultimedia.' "qtmultimedia-$suffix" qtmultimedia ae11b55fdcc779469db81f585e02e7eb45680f5d7f98e9b87a5f758cc5175bd2 qt
fetch '' x86_64-15.1.0-release-posix-seh-msvcrt-rt_v12-rev0-runtime runtime 36aaa82c37cbabf7376b8966fda6bac99d214fdc02ccee47307b7117642e8516 qt/bin
