# QVR Play

An independent viewer for **QNAP QVR Pro**. Watch live video, find a motion event and follow it across cameras without losing your place.

[Downloads](https://github.com/lsiudut/qvrplay/releases) · [Linux](#linux) · [Arch Linux](#arch-linux) · [Android preview](#android-preview) · [Windows preview](#windows-preview) · [User guide](docs/guide.md)

## Desktop

![Four live cameras with timestamps and bitrates above a shared recording timeline](docs/live.png)

Drag cameras into the grid, double-click for fullscreen and scroll to zoom. Seek once to replay the same moment on every camera. By default QVR Play switches streams as you resize the grid. On desktop and Android, choose **Live stream → High** or **Sub** in settings to lock the stream quality.

- **Listen to a camera.** Turn on audio in Settings to hear the active feed. Both desktop and Android can show timestamps and bitrate, and warn when playback falls behind.
- **Review motion.** Pick an alert to jump to the recording. The motion filter hides stop notifications. Choose **All events** for the full log.
- **Bookmark a moment.** Right-click the timeline to flag a time for the active camera. Click a flag to replay it or open **Bookmarks** to jump across cameras and dates.
- **Inspect a frame.** Press **Space** to pause, click **‹** or **›** to step and press **S** to save the displayed frame.
- **Export a clip.** Choose **Clip** on an alert to select 10 seconds before and 20 seconds after it. Adjust the range and export a silent MP4.
- **[Connect an AI client](docs/guide.md#local-mcp-access).** Optional local MCP tools can search events and sample live or recorded frames. Access is off by default.
- **Run [local YOLO detection](docs/guide.md#local-object-detection).** Choose an ONNX model in Settings and enable detection on individual feeds.

![Four paused views with motion alerts, two bookmark flags and a 30-second clip selected for the loading bay](docs/alerts.png)

## Android preview

Install the signed ARM64 APK from [Releases](https://github.com/lsiudut/qvrplay/releases) on **Android 10 or later**. Watch one camera at a time. Tap a motion event to replay it, pinch to zoom, or use the calendar to jump to a precise time.

**Follow a car across cameras.** During replay in portrait mode, swipe down on the video to pause. Every camera preview shows the same instant. Tap another view to continue from that point. In live view, switching cameras keeps you live.

![Android replay of a red car moving from North gate to Loading bay at 14:32:16 and East exit at 14:32:19. Each swipe pauses the video while the viewer picks the next camera.](docs/android-tracking.webp)

Tap the camera name to open the picker, or swipe left or right with one finger on unzoomed video to switch directly.

<details>
<summary>Android screenshots · Playback, camera picker, sign-in and notifications</summary>

<p align="center">
  <img src="docs/android-review.png" width="40%" alt="Android playback with a recording timeline and scrollable motion thumbnails">
  &nbsp;&nbsp;
  <img src="docs/android-picker.png" width="40%" alt="Android camera picker showing three other angles at the paused time of 14:32:16">
</p>
<p align="center">
  <img src="docs/android-login.png" width="40%" alt="Android sign-in screen with the QVR Play logo and a red dot on the notification bell">
  &nbsp;&nbsp;
  <img src="docs/android-notifications.png" width="40%" alt="Android notification history showing when snapshots and a video clip were saved">
</p>
</details>

Save a snapshot or the last 30 seconds to the gallery. The app remembers recent recorders and can encrypt saved passwords using Android Keystore. See the [Android build and installation guide](android/README.md).

*The animation combines simulated gestures and a 3D car scene with Android screens rendered by Robolectric. Screenshots use synthetic footage and sample events. The desktop offline demo uses moving test patterns.*

## Linux

Download the x86-64 AppImage from [Releases](https://github.com/lsiudut/qvrplay/releases). To try it offline, run these commands in the download folder.

```sh
chmod +x QVRPlay-*-x86_64.AppImage
./QVRPlay-*-x86_64.AppImage --demo
```

Omit `--demo` to connect over HTTPS. Name a session and optionally enable **Remember password** to reuse it in the viewer or the [standalone MCP server](docs/headless.md). Clear **Allow untrusted certificates** to verify the recorder’s identity. Only allow untrusted certificates on a trusted network.

Linux automatically selects [VA-API or VDPAU](docs/guide.md#video-performance) when available. Compatible VA-API systems support zero-copy display via DMA-BUF. The AppImage includes ONNX Runtime for CPU detection.

**[GPU inference for YOLO](docs/guide.md#experimental-amd-gpu-inference-on-linux) is experimental.** So far, we’ve tested it only on Linux with AMD ROCm and the MIGraphX provider for ONNX Runtime. To enable it, select **Try GPU inference (experimental)** in **Settings → YOLO**. The first run can take several minutes to compile the model. Detection continues on the CPU during setup and falls back to the CPU if the GPU is unavailable.

### Arch Linux

The [PKGBUILD](packaging/PKGBUILD) builds the current Git commit. With `base-devel`, `git` and `python` installed, run as a regular user from the repository root.

```sh
cd packaging
makepkg -si
qvrplay --demo
```

For local YOLO detection, install `onnxruntime-cpu` for CPU inference or `onnxruntime-rocm` for experimental AMD GPU inference.

### Build from source

Use Git, Python 3, Rust and Cargo, a C++17 compiler, pkg-config, Qt 6.8+ Quick, Widgets and Multimedia, and FFmpeg development libraries (libavcodec, libavformat, libavutil and libswscale).

```sh
cargo build --release --locked
./target/release/qvrplay --demo
```

## Windows preview

The experimental Windows 10 and 11 x64 build is portable and unsigned. It supports D3D11VA hardware decoding. Extract the entire ZIP and run `Demo.cmd` to try it offline. See the [Windows guide](docs/windows.md) for setup and cross-building from Linux.

Find the build version at the bottom of either login screen, in desktop **Settings → About**, or with `qvrplay --version`. See [versioning and release tags](docs/versioning.md).

## License

QVR Play is available under the [MIT License](LICENSE). Third-party libraries retain their own licenses.
