# QVR Play for Windows x64

This is an experimental, unsigned build for 64-bit Windows 10 and 11. Extract the entire ZIP into a writable folder. Keep the DLLs, plugins, and QML directories beside the executable.

- Run **Demo.cmd** for an offline check with four moving test cards.
- Run **qvrplay.exe** to connect to QVR Pro. Enter the recorder address and a viewer account. Clear **Allow untrusted certificates** to verify the recorder. Only use the default setting on a trusted network.
- Run **Debug.cmd** to log diagnostics in `qvrplay.log`. Close the player before switching modes.
- Run **OpenGL.cmd** for CPU decoding and OpenGL display. This also works for an initial test in Wine.
- If the video is blank or the UI freezes, try **Software.cmd**. It disables hardware decoding and uses Qt’s software renderer for this launch.
- For optional [YOLO detection](guide.md#local-object-detection), choose a model in **Settings → YOLO**. The ZIP includes Microsoft’s x64 CPU runtime. Right-click a feed to enable detection.

## Troubleshoot YOLO

Extract the entire ZIP into a fresh folder. Keep `onnxruntime.dll` and `onnxruntime_providers_shared.dll` beside `qvrplay.exe`. Install or repair the [Microsoft Visual C++ x64 Redistributable](https://aka.ms/vc14/vc_redist.x64.exe) if the runtime fails to load. Restart the player afterwards.

To test loading without a model or recorder, open PowerShell in the extracted folder and run

```powershell
Start-Process .\qvrplay.exe -ArgumentList '--check-onnx','--debug' -Wait
Get-Content .\qvrplay.log -Tail 6
```

Look for `ONNX Runtime session builder ready`. Windows error 126 can mean a missing dependency even when the DLL is present. Error 193 can indicate a wrong architecture. If you set `ORT_DYLIB_PATH`, clear it to test the bundled copy.

## Playback

The tile label shows **D3D11VA** when FFmpeg delivers hardware-decoded frames and **CPU** otherwise. Windows transfers decoded frames through system memory for display. The Linux DMA-BUF path is platform-specific.

Recent recorders, General settings and window geometry live in `%LOCALAPPDATA%\qvrplay` in `recorders.json`, `settings.json` and `window.ini`. Passwords are never saved. Keep local camera lists and logs private.

Use **Settings → About** to see the version and copy build details. Cross-building from a Git checkout requires Python 3.

## Try it in Wine

From the extracted folder containing `qvrplay.exe`, run the offline demo first.

```sh
wine cmd /c OpenGL.cmd --demo
```

Close the demo and run `wine cmd /c OpenGL.cmd` to connect to a recorder. The launcher sets Qt’s renderer inside the Windows process and enables logging. The default Direct3D path produced blank tiles in Wine during testing. Use native Windows to test D3D11VA.

## What to try

Start with one live tile, then add a second and double-click to switch between grid and full screen. Seek on the timeline, open an alert, and export a short clip to a new MP4 file. If something fails, report the Windows version, GPU, tile label, operation and whether **Software.cmd** helped. Redact private data from any diagnostics you share.

## Cross-build from Linux

The build script targets Arch Linux with a recent Rust toolchain, MinGW-w64 GCC and binutils, Python 3, Bash, curl, 7-Zip, tar, make, NASM, a native C compiler and Qt 6.12.1 host tools. It downloads checksum-pinned Qt 6.12.1 MinGW archives and FFmpeg 9.1 sources, plus the ONNX Runtime 1.32.0 CPU ZIP. Run from the project root.

```sh
rustup target add x86_64-pc-windows-gnu
JOBS=8 packaging/windows-build.sh
```

Look in `target/windows` for the portable ZIP. The build reuses the SDK and FFmpeg install there. Use a new absolute `CARGO_TARGET_DIR` to rebuild from scratch after changing either dependency. Set `QVRPLAY_MOC` to the host moc executable if qmake6 is unavailable.

The demo video is embedded in the player. The Windows build uses shared FFmpeg libraries for H.264 and HEVC decoding and in-process MP4 export. The included FFmpeg build has no network protocols or command-line tools.

## Components

QVR Play uses the MIT License. This package dynamically links [Qt 6.12.1](https://download.qt.io/archive/qt/6.12/6.12.1/submodules/) and [FFmpeg 9.1](https://ffmpeg.org/releases/ffmpeg-9.1.tar.xz). The links provide upstream sources. ONNX Runtime 1.32.0 is bundled under the MIT license. See the licenses directory for third-party notices and the included windows-ffmpeg.sh for the FFmpeg configuration.
