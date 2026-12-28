# QVR Play

An independent viewer for **QNAP QVR Pro**. Watch live video, find a motion event and follow it across cameras without losing your place.

[Downloads](https://github.com/lsiudut/qvrplay/releases) · [Desktop](#desktop) · [MCP](#ai-camera-review-with-mcp) · [Linux](#linux) · [Arch Linux](#arch-linux) · [Android preview](#android-preview) · [Windows preview](#windows-preview) · [User guide](docs/guide.md)

## Desktop

![Four live cameras with timestamps and bitrates, CPU, GPU and RAM meters, and a shared recording timeline](docs/live.png)

Drag cameras into the grid. Seek once to replay the same moment on every feed. Double-click a camera for fullscreen with its own timeline, calendar and bookmarks. Scroll to zoom the video or timeline, **Shift+scroll** to pan through time and **Esc** to return to the synchronized grid.

- **Find motion.** Click an alert to replay it. Orange outlines mark recorded motion. Red means motion happening now, even during replay. Click **LIVE** to check it, then **Return to playback** to pick up where you left off.
- **Bookmark or export.** Right-click the timeline to flag a moment for the active camera. Drag to select a range or choose **Clip** on an alert for 10 seconds before and 20 seconds after the event. Export the selection as a silent MP4.
- **Adjust a feed.** **Auto** picks a stream based on tile size. Right-click a camera and choose **Quality** to prefer its main stream for detail or its substream to save bandwidth.
- **Check performance.** Click **Available** in the header to switch from free system resources to QVR Play’s CPU and memory use. Linux also shows GPU activity when available.
- **Run [local YOLO detection](docs/guide.md#local-object-detection).** Choose an ONNX model in Settings and enable detection on individual feeds.

![Four cameras paused at the same instant, with the loading bay outlined in orange, two bookmarks and a 30-second clip selected](docs/alerts.png)

### Mark a paused frame

Press **Space** to pause. Click **‹** or **›** to step one frame at a time. In fullscreen, choose **Arrow** or **Box**, pick a color and drag on the picture. The marks stay aligned as you zoom and pan. **Ctrl+Z** undoes the last mark.

![Fullscreen loading bay with a yellow box around a van, a cyan arrow, the drawing toolbar and the camera timeline](docs/annotations.png)

Press **S** to save a PNG or **Ctrl+click** the camera icon to copy the frame. Both preserve your drawings at the original resolution. Resuming, seeking or stepping clears the marks and closes the snapshot window.

<details>
<summary>Pop out the whole frame while the main view stays zoomed in</summary>

![Separate snapshot window with the marked van, frame timestamp, Copy, Save snapshot and Resume all](docs/snapshot.png)
</details>

## AI camera review with MCP

> Show me the van at the loading bay. Pause when it arrives, zoom in and draw a box around it.

An AI client using the Model Context Protocol (MCP) can search events, check camera health and sample live or recorded images. For small details, an agent can [crop a frame at native resolution or find the sharpest view of a detail](docs/guide.md#inspect-details-at-native-resolution) with `snapshot_crop`. **Allow viewer control** also lets it select cameras, seek, pause, zoom, bookmark and [mark a frame](docs/guide.md#show-a-paused-frame). The agent can wait for the viewer to confirm the displayed frame’s timestamp.

- **[Desktop](docs/guide.md#local-mcp-access)** — Enable **Settings → MCP → Local MCP access** and copy the client configuration. Access and viewer control are both off by default. Your client may send images and event details to its AI provider.
- **[Headless Linux](docs/headless.md)** — Build the read-only server with `cargo build --release --locked -p qvrplay-mcp`. Run `qvrplay-mcp --listen Office` with a saved session and connect agents through `qvrplay --mcp` or `qvrplay-mcp --mcp`. The listener can share multiple recorders and reconnect on demand. No desktop or Qt installation is required.

Both MCP servers include two [skills](skills/). Select a prompt or ask your agent to call the corresponding read-only tool.

| Prompt | Tool | When to use it |
|---|---|---|
| [`image-manipulation`](skills/image-manipulation/SKILL.md) | `get_image_manipulation_guide` | Inspect small details, compare frames and straighten tilted signs or labels |
| [`reading-car-plates`](skills/reading-car-plates/SKILL.md) | `get_plate_reading_guide` | Review vehicle visits and verify ambiguous characters using the image guide |

Each skill is also available as Markdown at `qvrplay://skills/<name>/SKILL.md`. Reading either guide does not access a camera.

### Connect a desktop agent

Keep the viewer open and signed in. In **Settings → MCP**, choose **Claude Desktop**, **OpenCode** or **Codex**, copy the configuration and apply your permissions. Merge the snippet into your client settings and reconnect. For OpenCode on Linux you can also run the following in your project.

```sh
opencode mcp add qvrplay -- /usr/bin/qvrplay --mcp
opencode mcp list
```

The client launches `qvrplay --mcp` over stdio. Each tool call reaches the viewer through a local socket or Windows named pipe. Run `qvrplay --help` for launch options.

Ask the agent to call `get_status`, then `list_cameras`. Reuse the short camera alias (such as `cam2`) or an exact unique name. Pass the returned `session_id` on subsequent calls to catch a viewer restart or login change. If the client connects but the viewer does not respond, see [connection checks and error codes](docs/guide.md#check-a-desktop-connection).

<details>
<summary>Named sessions and MCP permissions</summary>

Give each recorder login a name. **Remember password** uses Secret Service on Linux or Credential Manager on Windows. The [server guide](docs/headless.md#session-and-password-options) covers unattended login and temporary sessions.

<p align="center">
  <img src="docs/login.png" width="38%" alt="Sign-in with a named Workshop session and optional password storage">
  &nbsp;&nbsp;
  <img src="docs/mcp.png" width="42%" alt="MCP settings with separate switches for local access and viewer control">
</p>
</details>

## Android preview

Install the signed ARM64 APK from [Releases](https://github.com/lsiudut/qvrplay/releases) on **Android 10 or later**. Tap a motion event to replay it, pinch to zoom, or use the calendar to jump to a precise time. Like the desktop viewer, Android supports audio, timestamp and bitrate overlays, **Auto**, **High** and **Sub** stream settings, and warnings when playback falls behind.

**Follow a car across cameras.** During replay in portrait mode, swipe down on the video to pause. Every camera preview shows the same instant. Tap another view to continue from that point. In live view, switching cameras keeps you live.

![Android replay of a red car moving from North gate to Loading bay at 14:32:16 and East exit at 14:32:19. Each swipe pauses the video while the viewer picks the next camera.](docs/android-tracking.webp)

Tap the camera name to open the picker, or swipe left or right with one finger on unzoomed video to switch directly.

**Find the exact second.** Hold the timeline until the phone vibrates and the timeline zooms in 2× from your current scale. Swipe quickly to cover minutes, then slow down for one-second adjustments. Release to play and restore the previous scale. The timeline keeps its zoom and position when you return from fullscreen.

<p align="center">
  <img src="docs/android-review.png" width="34%" alt="Android playback with the full-day timeline, Snap and Copy controls, and motion thumbnails">
  &nbsp;&nbsp;
  <img src="docs/android-fine-search.png" width="34%" alt="Long press expands the Android timeline to a minute centered on 14:32:06">
</p>

**Snap** saves the displayed frame to the gallery. **Copy** puts it on the clipboard. **Save last 30s** exports a clip ending at the displayed time.

<details>
<summary>Camera picker, saved logins and notification history</summary>

<p align="center">
  <img src="docs/android-picker.png" width="31%" alt="Other camera angles at the paused playback time">
  <img src="docs/android-login.png" width="31%" alt="Android sign-in with optional password storage">
  <img src="docs/android-notifications.png" width="31%" alt="Notification history for snapshots and clips">
</p>
</details>

Android remembers recent recorders and can encrypt saved passwords using Android Keystore. See the [Android build and installation guide](android/README.md).

*Screenshots use synthetic footage and sample data. The animation combines simulated gestures and a 3D car scene with Android screens rendered by Robolectric. The desktop offline demo uses moving test patterns.*

## Linux

Download the x86-64 AppImage from [Releases](https://github.com/lsiudut/qvrplay/releases). To try it offline, run these commands in the download folder.

```sh
chmod +x QVRPlay-*-x86_64.AppImage
./QVRPlay-*-x86_64.AppImage --demo
```

Omit `--demo` to connect over HTTPS. Clear **Allow untrusted certificates** to verify the recorder’s identity. Only allow untrusted certificates on a trusted network.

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
