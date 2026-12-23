# QVR Play

An independent desktop viewer for **QNAP QVR Pro** on Linux, with an **experimental [Windows x64 build](docs/windows.md)**. Watch live cameras, replay the same moment from several angles, and export clips.

![Dark theme showing four live cameras with timestamps and video bitrates above a shared recording timeline](docs/live.png)

Drag cameras into the grid, double-click for full screen, or scroll to zoom. QVR Play switches streams as you resize the grid. On Linux, it automatically selects [VA-API or VDPAU](docs/guide.md#video-performance) for decoding. Compatible VA-API systems also support zero-copy display via DMA-BUF.

## What’s new

- Right-click a feed for camera controls and optional **[local YOLO detection](docs/guide.md#local-object-detection)**. Choose your own ONNX file or [download a model](docs/guide.md#download-a-yolo-model) from Settings → YOLO.
- Spot **inactive cameras** and feeds that reconnect four or more times in an hour. Tiles turn black during recording gaps.
- Press **Space** to pause, click **‹** or **›** to step one frame, and press **S** to save the displayed frame as a PNG. A green ✓ confirms the save. A red × means it failed.
- Choose **animated fullscreen transitions** and optionally keep the other feeds connected.
- Pick a **light or dark theme** and one of six accent colors. Show timestamps and video bitrate across the grid. The interface is available in English and Polish.

## Review an event

Click the timeline to seek all visible cameras together, or pick an alert to jump to the event. **Clip** selects 10 seconds before and 20 seconds after the alert. Adjust the range and choose **Export MP4** to save video without audio.

![Light theme showing four cameras paused at the same moment, alert thumbnails and a 30-second clip selected for the loading bay](docs/alerts.png)

*The screenshots use AI-generated camera scenes. The offline demo uses moving test patterns.*

## Windows x64 (experimental)

The portable build for Windows 10 and 11 is unsigned and supports D3D11VA hardware decoding. Extract the entire ZIP and run `Demo.cmd` to try it offline. See the [Windows guide](docs/windows.md) for setup and cross-building from Linux.

## Try it on Linux

You’ll need Rust and Cargo, a C++17 compiler, pkg-config, Qt 6.8+ with Quick and Multimedia, and the FFmpeg libraries (libavcodec, libavformat, libavutil and libswscale). Include the Qt and FFmpeg development files. The player runs without the `ffmpeg` executable.

```sh
cargo build --release --locked
./target/release/qvrplay --demo
```

Omit `--demo` to connect over HTTPS. QVR Play remembers the recorder and username but never saves your password. Clear **Allow untrusted certificates** to verify the recorder’s identity. Use the default setting only on a trusted network.

[User guide](docs/guide.md) · [Hardware acceleration](docs/guide.md#video-performance) · [Troubleshooting](docs/guide.md#viewer-accounts-and-diagnostics)

## License

QVR Play is available under the [MIT License](LICENSE). Third-party libraries retain their own licenses.
