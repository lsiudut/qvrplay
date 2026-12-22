# QVR Play

An independent desktop viewer for **QNAP QVR Pro**. Watch live cameras, replay the same moment from several angles, and export a clip from any camera.

![Four live cameras above a shared recording timeline](docs/live.png)

Drag cameras into the grid, double-click for full screen, or scroll to zoom. QVR Play switches streams as you resize the grid and supports VA-API decoding and zero-copy display via DMA-BUF.

## Review an event

Click the timeline to seek all visible cameras together, or pick an alert to jump to the event. **Clip** selects 10 seconds before and 20 seconds after the alert. Adjust the range and choose **Export MP4** to save video without audio.

![Replay with alert thumbnails and a 30-second clip selected on the loading bay camera](docs/alerts.png)

*The screenshots use AI-generated camera scenes. The offline demo uses moving test patterns.*

## Try it on Windows

See the [experimental Windows x64 build](docs/windows.md) for portable setup, D3D11VA decoding, and Linux cross-build instructions.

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
