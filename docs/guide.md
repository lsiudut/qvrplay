# QVR Play user guide

[Back to the README](../README.md)

Experimental Linux desktop viewer for **QNAP QVR Pro**. Rust owns the recorder client, stream workers, playback clock, clip export, and optional alarm receiver. Qt 6 Quick provides the UI. A C++ bridge connects Qt video sinks to libavcodec and packages compressed video with libavformat. The Qt and FFmpeg dependencies are dynamic. This is an independent client, with no QNAP software required on the desktop.

## Run

Build prerequisites on Arch Linux include Rust with Cargo, a C++17 compiler, pkgconf, qt6-base, qt6-declarative, qt6-multimedia, qt6-multimedia-ffmpeg and ffmpeg. For hardware decoding, install a VA-API or VDPAU driver for your GPU. The build looks up moc with qmake6 and libraries with pkg-config. The frame buffer API requires Qt 6.8 or later.

```sh
cargo build --release --locked
target/release/qvrplay --demo
target/release/qvrplay
```

The demo is offline. Four virtual channels play the same two-second H.264 test pattern embedded in the executable. The player packages it as MPEG-TS in memory for live view and reuses the original frames for replay. No encoder is required. Camera names, activity and availability are simulated. Exit the demo process and launch normally for a real connection.

![QVR Play login window with Settings and recorder fields](login.png)

Enter a NAS hostname or IP, optionally followed by the HTTPS port, such as `192.0.2.20:443`. Use a QVR account with viewing and playback permissions. Only single-step password login is implemented. No password is saved. The default **Allow untrusted certificates** setting encrypts traffic but does not authenticate the recorder. An active intermediary could steal the credentials and video. Use this setting only on a trusted network. Clear the checkbox for certificate verification. All client requests require HTTPS. Redirects, proxies and cross-origin media are disabled. Session IDs may appear in NAS access logs. Disconnect drops the client session locally.

The login screen remembers each recorder address, port and username together. Give it a name at login or in **Settings → MCP**. Choose **Recent** to switch, or **×** to forget a session. The offline demo leaves this history alone. Select **Remember password** to store credentials after successful login. Uncheck it and sign in to remove a saved password. Linux uses Secret Service via `secret-tool` and Windows uses Credential Manager. See [standalone MCP](headless.md) for unattended login, storage and multiple recorders.

Login uses a fixed-size window. After login the camera grid restores its last size and maximized state from `$XDG_STATE_HOME/qvrplay/window.ini` (by default `~/.local/state/qvrplay/window.ini`). On Wayland the compositor chooses the position. On desktops that allow positioning, the player restores the saved position or centers the window if the old location is off screen. Expanding one camera does not overwrite the saved grid layout.

## General settings

Choose **Settings → General** on the login screen or in the camera window. **Apply** saves your preferences in `$XDG_CONFIG_HOME/qvrplay/settings.json` (by default `~/.config/qvrplay/settings.json`). The demo leaves your settings untouched.

The sign-in screen shows elapsed connection time. **Cancel** becomes available after three seconds. You can retry immediately. Any outstanding HTTPS request can finish in the background and its result is discarded.

**Live stream** applies to the whole grid, including fullscreen. **Auto** (default) chooses a stream based on tile size and zoom. **High** forces the main stream. **Sub** forces the substream and shows **Substream unavailable** for cameras that report only one stream. Replay and export use the recording regardless of this setting.

With **Auto** selected, right-click a live tile and hover over **Quality**. Choose **Prefer main stream** for detail, **Prefer substream** to save bandwidth, or **Auto** for size-based selection. A checkmark and the accent color mark the current preference. Each camera keeps its preference for the session. Global **High** and **Sub** temporarily disable these choices.

**Active camera audio** plays sound from the selected tile during live viewing and replay. Audio is off by default. Direct QVR streams can carry G.711, PCM or AAC-LC audio. HLS fallback, legacy video-only recordings and exported clips are silent.

**Video delayed** appears when there is no first frame for eight seconds, no new frame for four seconds, or video advances at less than 70% of normal speed over six seconds. Network congestion, a slow recorder or decoding trouble can all cause this. In **Auto**, choose **Prefer substream** to reduce live bandwidth when the camera offers a second stream. Right-click the tile and choose **Quality → Auto** to restore size-based selection.

**Language** switches between English (the default) and Polski. Choose **Apply** to update the interface and calendar immediately. To switch back, choose **Ustawienia → Ogólne → English → Zastosuj**. Camera names and event descriptions come from the recorder.

**Snapshot folder** sets where the player saves PNG files. Click the camera icon on any tile or press **S** for the active camera. **Ctrl+click** the camera icon to copy the image directly to the clipboard without saving a file or choosing a folder. The player captures the full frame currently in the video sink at its original stream resolution, including during replay or pause. Zoom and player controls are excluded. A green checkmark on the source camera confirms the save. A red × indicates failure. If no folder is set, the first click captures the frame before asking where to save it. The player remembers your choice. Clear it with **×** to ask again.

**Hardware acceleration** enables automatic decoder selection for live video, replay, frame stepping and recording previews. Changing it restarts visible streams at the current playhead. A paused replay picks up the change when you resume. `QVRPLAY_SOFTWARE=1` forces software decoding for the session.

**Parallel requests** sets the recorder connection’s HTTP concurrency limit from 1 to 16, with a default of 4. Changes take effect immediately. In-flight requests can finish. Choosing a recent recorder restores its saved limit. If the recorder frequently returns HTTP 503, try 2. Playback session cleanup has first priority, followed by playback and exports, then background work. Live and replay streams release their slots after startup, so the limit does not restrict the number of tiles. HTTP 429 and 503 pause the pool. Foreground GETs retry up to twice with backoff. The debug log records slot usage, queue waits and cooldowns.

**Keep other feeds in fullscreen** keeps the other cameras connected while you expand one camera. Hidden feeds keep their existing stream quality and follow pause and replay. This uses additional bandwidth and decoding resources. The option is off by default.

## Appearance

Open **Settings → Appearance** on either window. Choose **Dark** or **Light** and a green, blue, violet, pink, red or lemon accent. Changes preview immediately. **Cancel** restores the previous appearance and **Apply** saves it. The defaults are dark and green.

- **Animate fullscreen** expands a camera from its grid position and returns it to the same slot. Turn it off for instant switching.
- **Show stream timestamp** shows the displayed frame’s local time and adds milliseconds while paused. Wider tiles include the date. Both timestamps and animations are enabled by default.
- **Show video bitrate** is off by default. It measures compressed video over up to two seconds leading up to the displayed frame. The number excludes network overhead and can differ from network throughput during replay. A dash means there are too few samples.

## Local object detection

Right-click a live or replay tile to expand it, save a snapshot, pause or resume the grid, reset zoom, close the camera or switch YOLO on and off for that camera. Detection starts off. The Linux AppImage and Windows ZIP include the CPU runtime. All builds need a model you choose.

1. **AppImage and Windows ZIP users can skip to step 2.** For other builds, install [ONNX Runtime](https://github.com/microsoft/onnxruntime/releases) 1.20 or newer. On Linux, install your distribution’s package providing `libonnxruntime.so` or set `ORT_DYLIB_PATH` to the absolute path of the library. For older Windows packages, copy both DLLs from the `lib` directory of the official Windows x64 CPU package beside `qvrplay.exe`. See [Windows troubleshooting](windows.md#troubleshoot-yolo).
2. In **Settings → YOLO**, choose a trusted **.onnx** object detection model. Start with a small model such as YOLOv8n or YOLO11n. You can [download one in the player](#download-a-yolo-model) or [export your own weights](https://docs.ultralytics.com/integrations/onnx/).
3. Keep the **40%** minimum confidence or raise it to reduce false positives. Leave **Object labels** blank to see all classes. For a narrower selection, enter comma-separated labels from the model, for example `person, bicycle, car, truck, dog, cat`. Matching ignores case. A model without label metadata displays numeric IDs such as `#0`.
4. Choose **Apply**, then right-click a tile and select **Enable YOLO**. The YOLO badge shows how many objects passed the filters. **Disable YOLO** stops sampling that feed. Closing a camera clears its selection. The model path and filters are saved, and each new session starts with detection off.

![YOLO enabled on two synthetic feeds, with a vehicle detected at the loading bay](detection.png)

For a custom runtime, set `ORT_DYLIB_PATH` to an absolute library path before starting the player. If loading fails, the AppImage tries its bundled copy and then the system library. Run from a terminal to see loader errors, including any missing dependencies. With `--debug`, look for `ONNX Runtime loaded source=` in `qvrplay.log` to check whether the override, bundled or default runtime was selected. Restart the player to change runtimes.

Detection runs locally on the CPU by default. One worker samples up to about two frames per second per enabled, visible camera. Slower models and more cameras reduce the rate. A paused image is analyzed once and stepping requests a fresh analysis. Boxes can lag moving objects or miss brief events. They follow zoom and pan and stay out of PNG snapshots and MP4 exports.

The player keeps its existing decoder and display path. With DMA-BUF, each sampled frame requires a full-resolution readback. The worker scales its video planes to fit the model before inference. Other frames and feeds do not need that extra copy. No additional stream is opened.

Use an FP32 model with one RGB input in NCHW layout, batch size one, and one detection output. Supported layouts include YOLOv8/11 class scores with center and size coordinates and end-to-end rows with corner coordinates, score and class ID. Dynamic image dimensions default to 640. Segmentation, pose, classification and native PyTorch files are unsupported.

### Experimental AMD GPU inference on Linux

Install ROCm and an ONNX Runtime build with the **MIGraphX** provider. On Arch, use `onnxruntime-rocm` in place of `onnxruntime-cpu`. The AppImage includes a CPU runtime and can use a separate system installation for AMD inference. Leave `ORT_DYLIB_PATH` unset or point it at a MIGraphX-capable library. An explicit CPU-only override takes priority.

Enable **Settings → YOLO → Try GPU inference (experimental)**, apply the change and enable YOLO on a camera. The switch is off by default. Change it while watching to switch back to CPU without restarting playback. Video decoding has its own setting.

- On Linux, the MIGraphX worker requests blocking synchronization from HIP to reduce CPU time spent waiting for the GPU. If the runtime cannot set this flag, inference continues with its original scheduling policy. Launch with `QVRPLAY_HIP_WAIT=default` to compare with the runtime default.
- The first run of each model can take several minutes. QVR Play requests two parallel GPU compilation jobs by default. Set `MIGRAPHX_GPU_COMPILE_PARALLEL` before launching to override this. Detection continues on the CPU during preparation. Leave YOLO active until the backend shows **AMD MIGraphX**. Turning off detection on all feeds stops the worker and can discard unfinished compilation. Compiled models are cached under `$XDG_CACHE_HOME/qvrplay/migraphx` (usually `~/.cache/qvrplay/migraphx`) unless `ORT_MIGRAPHX_MODEL_CACHE_PATH` is set.
- Reopen **Settings → YOLO** while detection is active to see the backend and the last sample's processing time. This includes model input preparation, inference, worker communication and box processing. It excludes video decoding, frame scaling and model startup.
- If the provider is missing, setup exceeds ten minutes or inference fails, the viewer continues on CPU. To retry, turn the experimental switch off and apply, then turn it back on. With `--debug`, look for `MIGraphX worker ready after_ms=` and `YOLO backend=MIGraphX` in `qvrplay.log`. Driver errors appear in the terminal.

### Download a YOLO model

Open **Settings → YOLO → Get models…** from the login window or the camera grid. Pick YOLOv8, YOLO11 or YOLO26, then choose N, S, M, L or X. Start with **YOLO11 S** at **640 × 640**. Larger models and higher resolutions need more CPU. A high resolution cannot recover detail missing from a low-resolution camera substream.

- **640 px** downloads an official ONNX file directly. No Python or export tools are required.
- **Other resolutions** from 320 to 2048 in steps of 32 use the official weights and a local CPU export. Install [uv](https://docs.astral.sh/uv/getting-started/installation/) with `uvx` on your PATH and ONNX Runtime first. The first custom export can download several hundred MB of tools.

Click **Download** to start. **Cancel** stops the transfer or export. If you leave the library, the download continues. Return to the same selection and choose **Use model** to reuse a local copy. Click **Apply** to save the model choice. The player reads the input resolution automatically. Camera detection stays opt-in.

Files are saved under `$XDG_DATA_HOME/qvrplay/models/ultralytics-v8.4.0` (usually `~/.local/share/qvrplay/models/ultralytics-v8.4.0`) or `%LOCALAPPDATA%\qvrplay\models\ultralytics-v8.4.0` on Windows. The player verifies SHA-256 digests against the [official release](https://github.com/ultralytics/assets/releases/tag/v8.4.0) before installing ONNX files or passing weights to the exporter. If verification of an installed model fails, move that file out of the folder and download it again.

The models and exporter have [separate license terms](https://www.ultralytics.com/license), including [AGPL-3.0](https://github.com/ultralytics/ultralytics/blob/main/LICENSE) for the community release. Check those terms before deployment or redistribution. Neither is bundled with QVR Play.

## Local MCP access

The desktop viewer can share the active QVR Pro session with a local Model Context Protocol (MCP) client. Both switches default to off. For a first test, launch QVR Play with `--demo` and ask the client to list the cameras and take a snapshot of North gate.

1. Open **Settings → MCP** and turn on **Local MCP access**. Leave **Allow viewer control** off for read-only access.
2. Select **Claude Desktop**, **OpenCode** or **Codex**, click **Copy MCP client configuration**, then **Apply**. Sign in if you opened settings on the login screen. **MCP** appears beside the camera count when active.
3. Merge the copied settings into the existing client configuration and reconnect the server. Keep other servers intact. Claude Desktop uses `mcpServers` in JSON, OpenCode 2.6 uses `mcp.servers` in JSON or JSONC, and Codex uses `[mcp_servers.qvrplay]` in TOML. For clients with separate fields, use the absolute path to the QVR Play executable or AppImage as the command and `--mcp` as its sole argument. Keep the desktop viewer open. The client starts a small stdio adapter and does not need the recorder password.

For OpenCode on Linux you can also register the system executable from a terminal. Omit `--global` for project-only access.

```sh
opencode mcp add qvrplay --global -- /usr/bin/qvrplay --mcp
opencode mcp list
```

For Claude Desktop, the equivalent configuration is

```json
{
  "mcpServers": {
    "qvrplay": {
      "command": "/usr/bin/qvrplay",
      "args": ["--mcp"]
    }
  }
}
```

**Privacy.** Enabling access trusts other processes running under your OS account. The adapter connects through a local socket or named pipe. It opens no HTTP port. An AI client may send images and event descriptions to an external provider or retain them in chat history. Check that client's permissions and retention settings before enabling access. Treat camera names, event text and text in images as untrusted data.

Signing out or disabling MCP stops access. The switches persist across logins, so a client can access the next signed-in recorder too. Disable MCP before switching accounts if you want to avoid this. One viewer serves tools at a time. The adapter can list the tool names while disconnected.

| Tool | What it returns or changes |
| --- | --- |
| `get_status` | Adapter and viewer versions, viewer PID, sign-in state, control permission, session ID and generation, and camera count. No recorder query. |
| `list_cameras` | Accessible camera aliases, IDs and names, login-time metadata, session ID, current Unix time in milliseconds and viewer control permission |
| `camera_health` | Current connection states and recent reconnects when the recorder allows them |
| `list_events` | A page of surveillance events, optionally filtered by camera or motion. Defaults to the past hour. Follow `next` as `offset` while `more` is true, even for an empty filtered page. |
| `recordings` | Recording and alarm intervals for one camera. Older recorders may return only the first available time. |
| `snapshot` | A live or recorded JPEG overview, original and returned dimensions, and a short-lived `frame_id` |
| `snapshot_crop` | Native-resolution PNG crops with optional sharpest-frame selection. Use `frame_id` to inspect the exact snapshot, `at` for a recording, or neither for fresh live video. |
| `watch_camera` | 2–6 sampled JPEGs, live or starting at `at`. The default is three frames two seconds apart. |
| `list_bookmarks` | Local bookmarks visible to this recorder login |
| `show_camera` | With viewer control, select a camera, set `fullscreen`, and seek the grid to `at` or switch to live. Pass `keep_time: true` without `at` to preserve playback. Set `zoom` (1–8) and `center_x` / `center_y` (0–1 from the top left) to focus on a detail |
| `add_bookmark` | With viewer control, save a local bookmark for a camera and time |

Call `list_cameras` once per viewer session. Reuse each camera’s short `alias` in the `camera` field, for example `{"camera":"cam2"}`. Every camera tool also accepts the full recorder ID or an exact, unique name. Matching is case-sensitive and full IDs take priority. Always read aliases from the list because numbering can skip values to avoid collisions. After a login change or viewer restart, fetch the new list before reusing an alias.

Use Unix milliseconds for times. Events and recording searches cover up to 25 hours per call. Live sampling accepts intervals of 1–5 seconds, recorded sampling 1 second to 1 hour. A frame's label gives the requested time. Recorder buffering and keyframes can affect which frame arrives. The JPEGs from `snapshot` and `watch_camera` measure up to 1280 pixels on the longest side. Sampling runs separately from playback, one tool request at a time. It can stop early if the recorder is busy. The tools do not expose credentials, filesystem paths, clip export, settings changes or recorder administration.

### Inspect details at native resolution

Vision models often reduce large images. For small text or distant objects, start with `snapshot` and use `snapshot_crop` to inspect a small region of the original frame. This works on both desktop and headless servers, without changing the viewer.

For example, if the overview is 1280 × 720 and the source is 3840 × 2160, multiply each overview coordinate and dimension by three. More generally, use `source_width / width` horizontally and `source_height / height` vertically. Use integer source pixels measured from the top left. The following example returns exactly 200 × 200 pixels. Replace the camera and frame ID with the values from your calls.

```json
{"camera":"cam2","frame_id":"mLZ4Jp8w","x":300,"y":500,"width":200,"height":200,"padding":0}
```

By default, `padding` is `0.2`. A 200 × 200 box gets 40 extra pixels on each side so a slightly misplaced box still captures nearby details. Set it between 0 and 1. The original rectangle must fit inside the source. The server clips the extra margin at the edges and reports the resulting `x`, `y`, `width` and `height`. All returned images together can cover up to 3,145,728 pixels. The PNGs preserve native pixels.

**Finding a sharper frame** works best with a tight box around the detail you want to read. For example, request up to three views of a sign during one second of recorded video.

```json
{
  "camera": "cam2", "frame_id": "mLZ4Jp8w",
  "x": 1200, "y": 600, "width": 400, "height": 200,
  "selection": "sharpest", "time_window_ms": 1000,
  "count": 3, "minimum_spacing_ms": 300
}
```

Use either `at` in Unix milliseconds or a cached `frame_id`. The search centers on the requested time, stops at the present and needs recorded video. A recent live snapshot may take time to reach the archive. A recorder may provide smaller snapshots than its recording. If dimensions differ, use `at` and recording coordinates.

The server scores every available decoded frame inside the window using edge strength in the original box (minimum 3 × 3). The extra padding only affects the returned image. The box stays fixed, so a textured background can win if the subject moves away. Scores are useful for comparing frames in the same search.

- `time_window_ms` defaults to 1000 and accepts 1–5000.
- `count` defaults to 1 and accepts 1–3. Strongest matches come first, with ties favoring the center. Each PNG follows its metadata, including `actual_frame_time` in Unix milliseconds, `offset_ms`, `frames_analyzed` and `sharpness_score`.
- `minimum_spacing_ms` defaults to 300 (1 when stacking) and accepts 1–5000. Fewer matches can come back when frames are too close together.

The server keeps one original frame per recorder session for up to 120 seconds. A successful search caches the winner. Use its `frame_id` with the default `selection` of `exact` for more crops without contacting the recorder. A new snapshot, fresh crop or search replaces it, even for another camera. If the ID expires or the session changes, request a new snapshot. `watch_camera` leaves the cached frame intact.

**Inspecting small text.** Add `enhancement` to a crop request to get a second PNG after the untouched original for each result. This example averages nearby frames of a stationary detail and enlarges the result fourfold.

```json
{
  "camera": "cam2", "at": 1767261600000,
  "x": 980, "y": 510, "width": 80, "height": 24,
  "selection": "sharpest", "time_window_ms": 2000, "count": 1,
  "enhancement": {
    "stack_frames": 5, "grayscale": true, "auto_contrast": true, "upscale": 4
  }
}
```

- `stack_frames` accepts 1–7 and defaults to 1. Above 1, use `sharpest` with `count: 1`. The server aligns candidate crops to the winner within four pixels and rejects poor matches. Check `enhancement.frames_used` and `source_times_ms` to see which frames contributed. For moving subjects, use separate crops and reposition the box as the subject moves.
- `grayscale` and `auto_contrast` default to false. Contrast stretches the central 98% of luminance values and can amplify noise. `upscale` accepts integer factors from 1 to 6. Compare uncertain strokes with independent original frames. Enlargement cannot restore missing detail.
- To level tilted text, set `slope` between −1 and 1 (default 0). A baseline that rises eight pixels over 80 pixels from left to right has slope −0.1. Allow enough padding to avoid clipping. The combined pixel limit includes both original and enhanced images.

**Rotating or correcting perspective.** For a tilted line of text, use `"enhancement": {"rotation_degrees": -12}` to rotate 12 degrees counterclockwise. Positive angles turn clockwise. The canvas expands to keep the whole crop visible. Choose one of `rotation_degrees`, `perspective` or `slope` per request.

If the far end of a sign looks smaller, use four corners to straighten it. First obtain the original crop PNG. Repeat the same crop with its cached `frame_id`, keeping the same box and padding. Use the original **crop's** coordinates, including padding. Measure from its top left, with x increasing rightward and y downward. An image of width 160 and height 60 extends from (0, 0) to (160, 60).

```json
{
  "camera": "cam2", "frame_id": "mLZ4Jp8w",
  "x": 980, "y": 510, "width": 160, "height": 60, "padding": 0,
  "enhancement": {
    "perspective": [
      {"x": 12, "y": 20}, {"x": 144, "y": 5},
      {"x": 150, "y": 42}, {"x": 14, "y": 50}
    ],
    "grayscale": true, "upscale": 4
  }
}
```

Order the corners as you would read the sign, starting at **top left → top right → bottom right → bottom left**. The second PNG shows only the selected quadrilateral mapped to a rectangle. By default each dimension follows the longer of the opposing edges. If you know the object's physical proportions, supply `aspect_ratio` (width divided by height, 0.05–20) inside `enhancement`. This expands the compressed axis. An inaccurate corner or ratio can distort characters, so verify the result against the first PNG.

### Check a desktop connection

`initialize`, `ping` and `tools/list` work in the stdio adapter even when the viewer is closed. Each tool call opens a fresh local connection. Start with `get_status` and `list_cameras`. Pass the optional `session_id` from that list alongside the `camera` selector on subsequent requests. The viewer checks it before reading recorder data or changing the display. Without it, calls use the current login. A generation counter can repeat across process restarts, so compare the full session ID.

The viewer stops listening when signed out or sharing is disabled. If unreachable, `get_status` returns `connected: false` and `signed_in: null` because the adapter cannot distinguish these cases from a closed viewer. A connected viewer does not guarantee recorder connectivity. Use `camera_health` for that.

Tool failures include a JSON `code` and `error` in both the text response and `structuredContent`. Invalid arguments return a JSON-RPC validation error.

| Code | What to check |
| --- | --- |
| `VIEWER_UNAVAILABLE` | Open the viewer under the same OS account, enable MCP and sign in. |
| `VIEWER_INCOMPATIBLE` | Update the viewer and restart both it and the client adapter. |
| `VIEWER_BUSY` | Another call is running. Retry after it completes. |
| `SESSION_CHANGED` | Login, permissions or viewer process changed. Confirm the intended recorder before refreshing the camera list. |
| `UNKNOWN_CAMERA` | Check `available_ids`. If a truncated ID matches just one suffix, verify `suggested_alias` before retrying. Partial IDs never select a camera. |
| `AMBIGUOUS_CAMERA` | More than one camera has that name. Choose one of the returned `matching_aliases`. |
| `CONTROL_DISABLED` | Viewer control requires separate permission in Settings → MCP. |
| `VIEW_CHANGED` | The selection or playback changed during the request. Check with the user before taking over again. |
| `FRAME_UNAVAILABLE` or `FRAME_TIMEOUT` | No usable frame arrived. Check camera health and the requested time against `recordings`. |
| `PRESENTATION_TIMEOUT` | A frame arrived but display was unconfirmed. Restore the viewer window. |
| `VIEWER_TIMEOUT` | No acknowledgement from the UI. The adapter cannot determine frame state. |

### Show a paused frame

For an investigation, call `show_camera` with the camera ID and time of interest. For example, these arguments expand the camera, zoom in and pause the grid.

```json
{
  "camera": "demo1",
  "at": 1798293600000,
  "paused": true,
  "fullscreen": true,
  "zoom": 3.5,
  "center_x": 0.72,
  "center_y": 0.38,
  "wait_for_frame": true,
  "snapshot_window": true,
  "annotations": [
    {"type":"box", "x1":0.65, "y1":0.31, "x2":0.78, "y2":0.46},
    {"type":"arrow", "color":"cyan", "x1":0.59, "y1":0.49, "x2":0.64, "y2":0.42}
  ]
}
```

With `paused: true`, the viewer looks for the last frame at or before `at` in the available recording near that time. In live view it freezes the first available frame. To pan or zoom without moving the playhead, omit `at` and set `keep_time: true`. Add `paused: false` to resume.

By default the tool returns `{"queued":true}` immediately. With `wait_for_frame: true`, it waits up to 15 seconds for the selected camera and a window frame swap. A successful response includes `displayed`, `requested_time` (null if omitted), `actual_frame_time` in Unix milliseconds, `paused`, `fullscreen`, `zoom` and the effective image center. The other cameras may still be loading. Missing video, an interrupted selection or a timeout can produce a tool error. A minimized window may need to be restored to present a frame.

Use `snapshot_window: true` to open a separate window with the whole paused image, even if the viewer is zoomed in. Set it to false to close the window. Annotations use coordinates from 0 to 1 in the original image, starting at the top left. An arrow points from the first point to the second. A box uses opposite corners. Choose `yellow` (default), `red`, `cyan` or `green`. A window or a nonempty drawing list implies pause.

To edit the current frame, send `keep_time: true` and an `annotations` array of up to 32 shapes. The array replaces existing drawings, including manual edits. Omit it to preserve the drawings or send `[]` to clear them. The viewer reports `annotation_count` and `snapshot_window` when you wait for a frame. The desktop save and copy actions include drawings. The separate MCP `snapshot` tool samples the recorder directly.

## Camera health

The camera list shows connection status independently of recording and playback. Hover over a camera for its status and reconnect count. QVR Play checks the recorder every 15 seconds. A camera that stays in the connecting state for 30 seconds is marked **Inactive**. A failed check gives an unknown status. Past recordings remain accessible.

**Unstable** appears after four recoveries in a rolling hour. The player checks recent surveillance logs at login and about once a minute when permitted. On busy recorders it reads at most three pages of 500 events per check. It also tracks observed camera recoveries and retries live streams that drop during viewing. To avoid counting the same outage twice, it uses the highest count from these sources. Without log access, brief interruptions between polls can go undetected. Intentional view changes and failed retries do not count as recoveries.

## Notifications

Open the bell on the login screen, camera grid or fullscreen view to read recent messages. A red dot marks new messages and clears when you open the list. You can select and copy text from a row. Matching messages within a minute share a row with a repeat count. Recorder events remain in **Alerts**.

**Log folder** opens the directory containing `notifications.log`. QVR Play saves app messages and errors automatically, one JSON record per line with a UTC timestamp. The viewer shows local time and restores the last 200 records as read on startup. It keeps one previous file, `notifications.log.1`, when the log reaches 512 KiB. Demo mode keeps its history in memory.

- Linux uses `$XDG_STATE_HOME/qvrplay`, normally `~/.local/state/qvrplay`.
- Windows uses `%LOCALAPPDATA%\qvrplay`.

Camera names appear only during the session. The log stores recognized app messages and status codes, replacing unrecognized details with a privacy notice. Review logs before sharing them.

## Viewer accounts and diagnostics

You can sign in without camera discovery or surveillance log permissions. If the management camera list is unavailable or empty, QVR Play tries the recorder’s Streaming Output channel list with the same account. If neither list provides cameras, open **Alerts** to read any events your account can access. These entries have no thumbnails or playback controls.

If QVR denies log access, the player stops requesting logs until you reconnect. Live video, playback and alarm recording intervals remain available according to your permissions.

If you have viewing rights but neither list shows your cameras, put a private `qvrplay-cameras.json` in the working directory or point `QVRPLAY_CAMERAS` at a file. The file is matched against the HTTPS origin and exact username. Each camera still needs the recorder’s authorization. Only include GUIDs for channels granted to that user. The example uses placeholders.

```json
{
  "host": "nas.example.com",
  "user": "viewer",
  "datas": [
    {"guid":"CHANNEL_GUID","name":"Entrance","streams":2,"frame_rate_setting":20}
  ]
}
```

Keep this file private. It contains channel identifiers and labels. Do not put credentials in it. The player reads the local list before discovery for a matching login. It does not read other clients’ files.

Run `target/release/qvrplay --debug` from the project directory to append diagnostics to `qvrplay.log`. Use `tail -f qvrplay.log` while reproducing a problem. This detailed trace is off by default. This trace excludes credentials, session IDs, URLs, camera names and video images. Qt and FFmpeg can independently write to the terminal.

Follow one `ThreadId` to see the request status, numeric QVR code and first decoded frame. For direct live streams and binary replay, the first six packets include the four-character type (`fourcc`), additional header length (`extra`) and declared packet size (`size`) in bytes. An unknown packet also logs the preceding packet’s type and lengths. This helps identify a framing error before the decoder receives video.

## Viewer

The desktop header shows idle CPU and available system RAM. Click **Available** to see QVR Play’s CPU usage and resident RAM. Click again to switch back. Both CPU readings use 100% for all cores combined. The meters refresh once a second while visible and turn orange below 10% availability. On Linux the app totals include the MIGraphX worker when running, so shared memory may count twice.

On Linux, the GPU meter shows idle capacity on the first active DRM card reporting `gpu_busy_percent`. In **QVR Play** mode it estimates usage of the app’s busiest GPU engine from driver timing counters. A dash means timing data is unavailable. The two readings measure different things and may not add up to 100%.

- Click cameras or drag them into the grid. Drag a tile to swap positions. Middle-click a tile to close it. Click a tile to make it the active export camera. The highlighted border identifies it.
- Double-click a tile or use F11 to enter single-camera full screen. The timeline, calendar and bookmark list focus on that camera. Use the button beside the bell to hide or show the timeline. This choice lasts for the session and only affects fullscreen. Scroll over the timeline to zoom and Shift+scroll or swipe horizontally to pan. A seek keeps the grid synchronized when Escape restores it. Scroll over video to zoom up to 8× and drag to pan. Zoom out to rearrange.
- Pause a fullscreen camera and select **Arrow** or **Box**, choose a color and drag on the picture. Select the same tool again to pan. **Undo** or Ctrl+Z removes the last drawing. **Clear** removes all of them. **Pop out** opens the full image in a separate window. Saving or copying a snapshot includes the drawings at the frame’s original resolution. Resuming, seeking or stepping clears them and closes the snapshot window.
- When you zoom in on a fullscreen camera, a miniature in the lower right shows the entire frame. Drag the highlighted rectangle to pan or click elsewhere in the miniature to jump there. Scroll back to 1× to hide the miniature. It uses the same video frames as the main view during live viewing and replay.
- A live tile smaller than 850 × 600 physical pixels requests stream 1. Larger or magnified tiles request stream 0. If the substream fails, the client tries the main stream. The tile shows which decoder produced its frames.
- Click the timeline to seek all visible cameras to a common wall-clock time. When a recording ends or skips over a gap, its tile goes black to avoid showing an outdated frame. **J** jumps back ten seconds, including from live video. **L** jumps ahead ten seconds and returns to live at the current time. Live returns to today. Dates use the desktop's local timezone and actual midnight boundaries.
- Right-click the timeline to bookmark a moment for the active camera. Click its flag to seek, or right-click the flag to remove it. **Bookmarks** lists saved moments across cameras and dates. Choosing one adds the camera to the grid if needed and synchronizes playback.
- Bookmarks are saved locally for each recorder address and username. They point to footage on the recorder and do not prevent it from being overwritten. After login, a background check removes bookmarks when the recorder confirms a gap around the saved time. Recent footage, inaccessible cameras and unconfirmed results are left alone.
- **Space** pauses live video or replay on the displayed frame. Use **‹** and **›** or press **,** and **.** to step backward and forward. Either arrow also pauses a playing feed. The active camera determines the frame time. Other visible cameras follow that time. Press **▶** or **Space** to resume. The paused image stays visible until a newer frame arrives. The player uses buffered frames when available while it opens the recording. Within three seconds of live, playback returns to live after the short replay. **Live** goes straight to the current feed.
- Stepping uses up to six seconds of compressed video per feed, including about 1.7 seconds of prefetch after pausing. When needed, the player requests a short recording around the cursor and decodes from a keyframe. Each of the recent and recording buffers is capped at 8 MiB per feed. Beyond the local buffer you need an available recording and replay permission. Relative live clocks use an estimated wall time, so recorded footage may differ slightly when switching from live.
- Open the calendar above the timeline to browse months. Dates highlighted in the accent color have confirmed footage for at least one camera in the grid. An orange outline means the grid also has events that day. Unconfirmed dates remain selectable. Choosing a day seeks the grid to the first known recording or local midnight.
- The timeline refreshes when you change cameras or dates and about every ten seconds for today. When a recording reaches the last check, a lighter strip in the accent color follows live video for up to 15 seconds while confirmation is pending. Some recorders take longer to check a month. Use **Refresh** to recheck the month. Press **Stop**, switch months or close the calendar to cancel pending checks.
- Hover over the timeline to preview the active camera without seeking. Known gaps show **No recording** without requesting a thumbnail. Hold the pointer still for half a second to request a frame. Moving it again cancels queued preview work. Timeline and alert previews share a single worker slot and start at most once per second. A preview served from the in-memory cache needs no recorder request. Scroll on the timeline for finer time selection. Drag a range from either end and choose **Export MP4**. Save to a new local filename. Export copies H.264 or HEVC without audio or transcoding. Timing assumes the camera's configured frame rate. Gaps, pre-roll and variable frame rates can affect clip duration. Keep the application open until saving completes.

## Downloads

**Export MP4** opens the Downloads panel. Keep watching or queue more clips from other cameras. The header shows the number of pending clips and the current percentage even with the panel closed. The queue runs one transfer at a time to limit recorder load. Progress tracks recording timestamps through the requested range. The byte counter measures compressed video received, so it can differ from the final file size.

Cancel an active or queued item, retry a failed or cancelled item, or open a saved file’s folder. **Clear finished** removes rows from this session’s list and leaves files alone. Each file is written to a temporary file next to the destination and published only after libavformat finishes writing the MP4 container successfully. Exports never replace existing files. Closing with unfinished jobs asks whether to cancel them. A blocked recorder request can remain open until its next read or timeout after local cancellation.

## Alerts

**Red means live motion.** A watched camera gets a red outline for six seconds when a new motion start arrives, even while you review another date. The player checks surveillance logs every ten seconds. An optional external alarm index can also trigger the outline. During replay, click the red **LIVE** badge to bring the grid live and select that camera. **Return to playback** restores the previous time, pause state, timeline zoom and clip selection. Choose **×** to stay live.

**Orange means recorded motion.** Each tile follows its displayed frame. The orange border pulses slowly during playback and stays steady while paused. If both events coincide, red appears outside orange. The selection border keeps your chosen accent. Turning off animations makes both outlines steady. Reviewing a recording does not add notifications.

The player uses alarm recording intervals when available and five-second markers for motion starts. It can fetch log entries around the playhead before you load older pages in the drawer. Motion stops do not trigger either outline.

Open **Alerts** on the right to see surveillance events for the timeline day, newest first. The **Motion only** filter shows motion starts from surveillance logs by default. Switch to **All events** for other log messages, including motion stops. The filter recognizes English and Polish descriptions. External event markers and alarm recordings without log descriptions remain visible. **All cameras** toggles the filter to **In grid**. Select an alert to add its camera if needed and seek all visible cameras to that time. Choose **Clip** on a card to zoom to a two-minute window and mark ten seconds before and twenty seconds after the alert. The range is limited to the selected day and the footage time up to now. Use **Export MP4** to save it. The viewer fetches 50 log entries at a time. **Load older alerts** fills in older entries and their orange timeline markers. Today’s list refreshes every ten seconds. The five-second marks indicate event times, not measured durations.

Visible rows request timestamped JPEGs. Qt decodes and scales these in memory. If snapshots are unavailable, the viewer feeds recorded packets directly to libavcodec and scales the first decoded frame at or after the requested timestamp. With hardware decoding, only that frame is downloaded from the GPU. Alerts and timeline previews share an in-memory cache of up to 80 images, each at most 256 × 144 pixels. The player uses FFmpeg libraries in-process for playback, previews, the offline demo and MP4 export. A log entry can outlive its footage. In that case the panel shows **No preview**.

Without log access the drawer lists alarm recording intervals for the grid when available. If the recorder cannot provide intervals, **Find next alarm recording** requests the first alarm-only playback frame for the active camera. Each subsequent click advances the search by at least a minute. This can skip nearby alarms or find another part of a long recording. The external event index below also works without log privileges.

## Optional alarm receiver

QNAP describes event rules that invoke an action URL in the [developer portal](https://www.qnap.com/en/solution/qvr-developer). This optional receiver records **new notifications**. It does not retrieve the NAS's historical event database.

Run the receiver separately with its own writable absolute index path. Replace the example bind address with the receiver’s LAN address. Use a PEM certificate chain and key for a hostname reachable from the NAS. Restrict incoming connections to your recorder on a trusted LAN. Do not publish this port on the internet. This simple listener processes one request at a time. The URL contains a secret, so keep it out of shared logs.

```sh
export QVRPLAY_INDEX="$HOME/qvr-events.json"
export QVRPLAY_BIND="192.0.2.30:9443"
export QVRPLAY_CERT="$HOME/receiver-chain.pem"
export QVRPLAY_KEY="$HOME/receiver-key.pem"
export QVRPLAY_SECRET="$(openssl rand -hex 32)"
target/release/qvrplay --events
```

Keep the secret stable between launches. In QVR Pro, create a per-camera event rule with an HTTPS GET action pointing to `https://receiver.example.com:9443/alarm/SECRET/GUID`. Substitute the secret and camera GUID. Right-click a camera in the sidebar to copy its GUID. The recorder must support HTTPS actions and accept the receiver certificate. Start the viewer with the same index path in another terminal.

```sh
QVRPLAY_INDEX="$HOME/qvr-events.json" target/release/qvrplay
```

The receiver keeps the latest 10,000 notices with receipt times and five-second markers. Orange marks indicate events. A fresh event briefly flashes the corresponding live tile. The viewer rereads the file every 2.5 seconds. An external exporter may instead supply an array of intervals using Unix milliseconds. Use one index per recorder and only one writer. An example with a recording and an event follows.

```json
[
  {"id":"CAMERA_GUID","start":1770000000000,"end":1770003600000},
  {"id":"CAMERA_GUID","start":1770000300000,"end":1770000305000,"event":true}
]
```

## Protocol notes and compatibility limits

The [QNAP developer portal](https://www.qnap.com/en/solution/qvr-developer) describes the API and provides an application route. The [QVR Pro API 1.2 specification](https://download.qnap.com/Surveillance/QVRProAPI/qvr_pro_api_1.2.0-20210106.yaml) describes streaming and replay.

| Operation | Evidence and assumptions |
| --- | --- |
| Login | Form POST to `/cgi-bin/authLogin.cgi` with user, Base64 password and serviceKey. Parse authSid from XML. See [QTS POST example](https://github.com/yacchi/pve-qnap-plugin/blob/main/docs/qnap-api.md). |
| Cameras and live streams | Use `/qvrpro/camera/list` for discovery, then `/qvrpro/streaming/getstream.cgi` for authenticated direct HTTPS video. Despite an image/jpeg response type the server sends binary packets after a numeric status line. The 56-byte headers carry a packet type and timestamp in milliseconds. Some recorders include the additional header in the declared size for q264, q265 and interleaved G711 packets. A G711 packet with `extra=8 size=2008` occupies 56 + 2008 bytes in both live and replay. Audio is skipped. QVR HLS sharing is an H.264 fallback using same-origin HTTPS MPEG-TS segments. |
| Replay | Use `/qvrpro/apis/qplay.cgi` with open, timecontrol disabled, play, get and close. A successful open alone did not start playback. Request source frames without GOP download mode. Decode keyframe pre-roll and pace 30-second chunks with the shared clock. Late frames are dropped. Older q264 envelopes are also recognized. |
| Events | The surveillance log uses `/qvrpro/logs/logs` with `log_type=3`, camera GUIDs and millisecond bounds. Firmware returned `items`, `global_channel_id` and `UTC_time`. Timestamped snapshots use `/qvrpro/camera/snapshot/{guid}` with `image_ts`. Alarm replay uses `recording_type=1`. |

## Video performance

Linux tries **VA-API**, then **VDPAU**, then **CPU** for each stream. If a driver cannot initialize for a particular codec or profile, other tiles can still use the GPU. Windows uses **D3D11VA** when available.

To test VDPAU without a recorder, run the offline H.264 demo with hardware acceleration enabled.

```sh
QVRPLAY_HWACCEL=vdpau target/release/qvrplay --demo --debug
```

Look for **VDPAU** on each tile. This setting skips VA-API and allows CPU fallback. Use `QVRPLAY_HWACCEL=vaapi` to test only VA-API, or omit the variable for automatic selection. VDPAU requires an X11 display (XWayland works on Wayland) and a compatible driver. If the tile shows **CPU**, check `vdpauinfo` for the stream's codec and profile. VDPAU transfers decoded frames through system memory for display.

On Linux with Qt 6.12, an OpenGL/EGL scene graph and suitable VA-API drivers, the decoder exports surfaces as DMA-BUFs. Qt imports these as textures, avoiding a full-frame download, CPU pixel conversion and upload on each frame. This path is detected at build time using the matching Qt 6.12 private development headers. Rebuild when changing Qt versions. Set `QVRPLAY_NO_PRIVATE_QT=1` during the build to use only public Qt APIs.

At runtime the viewer falls back to system memory if export or texture import fails. Qt can share the decoder's existing YUV420P, NV12 and P010 buffers by reference. For other pixel formats the player still uses FFmpeg for conversion. The software scene graph uses a CPU image fallback.

- Run `target/release/qvrplay --debug` and look for `backend=VA-API`, `backend=VDPAU` or `backend=CPU` in `qvrplay.log`. A `dmabuf=true` entry for the same job confirms GPU texture import.
- For display issues try `QVRPLAY_NO_DMABUF=1 target/release/qvrplay` to keep hardware decoding with memory transfers.
- To disable all hardware decoding, use `QVRPLAY_SOFTWARE=1 target/release/qvrplay`.

### Repeatable GPU benchmark

Use the normal desktop session with the window visible. These commands create two short synthetic HEVC files under `target/benchmark`, build the test-enabled executable and show a four-tile window for about 12 seconds. No credentials or NAS connection are needed. Only the benchmark preparation script needs the `ffmpeg` command with libx265. The benchmark runner uses Python 3 on Linux.

```sh
sh tests/prepare-benchmark.sh
cargo build --release --locked --features smoke
QVRPLAY_VIDEO_STATS=1 python3 tests/benchmark.py
QVRPLAY_NO_DMABUF=1 python3 tests/benchmark.py
```

The benchmark uses two independent 3840 × 2160 decoders and two 3072 × 2048 decoders at 20 fps each. It samples viewer CPU time over eight seconds after warm-up, counting a fully busy logical CPU as 100%. Frame counts measure delivery to Qt video sinks. Network processing and compositor CPU time are excluded. The test saves a synthetic preview to `target/benchmark/grid.png`.

Compare CPU usage at the same delivered frame rate. Disabling DMA-BUF still allows VA-API decoding, so this comparison measures the cost of moving decoded frames into system memory.

See the [experimental Windows build](windows.md) for platform-specific instructions. macOS and other QVR editions are untested.

## Verification

```sh
cargo test --locked
cargo clippy --all-targets --all-features -- -D warnings
tests/smoke.sh
```

To exercise ONNX Runtime with your own trusted model, run `QVRPLAY_TEST_MODEL=/path/to/model.onnx cargo test --locked reopen_and_run_model -- --ignored`. This opens the model twice and checks inference on a generated frame after each load.

The smoke test runs Qt offscreen with the QtTest QML module and launches the player with an empty executable search directory. It checks four live video sinks, grid reordering, synchronized replay mode, full screen, settings, calendar navigation, recording scans, alert and timeline previews, clip selection, keyboard navigation, cancellation and queue progression, and an MP4 checked by ffprobe. It prints a temporary directory with screenshots and the clip. This fixture substitutes HTTP response bodies in-process, so it cannot validate TLS, endpoint compatibility or the alarm listener's networking.

On Linux, use the same `QVRPLAY_TEST_MODEL` variable with `MIGRAPHX_GPU_COMPILE_PARALLEL=2 cargo test --release --locked benchmark_migraphx -- --ignored --nocapture` to compare CPU and MIGraphX on a synthetic input. Set `QVRPLAY_PROFILE_GPU=1` to write the ONNX Runtime profile to the current directory. For an end-to-end check, run `QVRPLAY_TEST_PROVIDER=MIGraphX cargo run --release --features smoke -- --demo` with that model. Set `QVRPLAY_TEST_PROVIDER=fallback` with a CPU-only runtime to test automatic fallback. Both checks in the demo also switch back to CPU during playback.

To test window restoration with a Wayland compositor, run `QVRPLAY_SMOKE_PLATFORM=wayland tests/smoke.sh`. The demo opens a visible window and tests returning to the maximized grid with both Escape and Exit. Leave the window focused until it closes.

For a real recorder test, first verify camera enumeration and one main stream. Shrink the window to exercise the substream. Check the decoder label on a supported device, then compare simultaneous replay of an identifiable event across two cameras and inspect a short exported clip. If a request fails, useful diagnostics include the QVR Pro and QTS versions, the operation, HTTP status, and redacted field names. Keep credentials, session IDs, signed media URLs, camera addresses and actual footage private.
