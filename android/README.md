# QVR Play for Android

Experimental single-camera viewer for ARM64 phones running Android 10 or later. Kotlin and Jetpack Compose handle the interface. The same Rust library as the desktop viewer handles QVR login, discovery, events and compressed packets. Android MediaCodec decodes H.264 and HEVC to a video surface. Device codec support determines the maximum resolution.

## Try it

Install the debug APK on a test phone with `adb install -r android/build/outputs/apk/debug/qvrplay-debug.apk`. Enter a hostname or IP with an optional HTTPS port. Choose a camera, then try these controls.

- Tap the gear on the login screen, camera list or camera view to enable camera audio, show the time or show the received video bitrate. Changing audio reopens playback. Audio is off by default. G.711, PCM and AAC-LC are supported. Saved clips are silent.
- **Live stream** applies to the live camera view, camera list and live picker. **Auto** keeps the usual snapshot previews and opens cameras on the main feed with a manual Main/Sub switch. **High** forces the main stream. **Sub** forces the substream and shows **Substream unavailable** on single-stream cameras. Forced modes use direct video for previews, which can increase data usage. Replay and saved clips are unaffected.
- A delayed-video warning appears if frames stop or fall behind. In **Auto**, tap **Switch to substream** on a main live feed when a second stream is available.
- During sign-in, **Cancel** becomes available after three seconds.
- Tap the bell to review notifications. A red dot marks unread messages. The app keeps the latest 100 entries on the device, groups consecutive repeats and lets you clear the history. It stores message types, times and counts without credentials, camera names or raw recorder responses.
- Camera previews load when you open the list and refresh every 30 seconds in the foreground. The app fetches at most two thumbnails at a time.
- Tap an event to start three seconds earlier. Visible rows request thumbnails from the event time. If QVR denies snapshots, the player tries recorded video. **Motion only** hides motion stops and other log entries by default. Switch to **All events** to see unfiltered log messages. Without log permission, the list shows available alarm intervals.
- Pull down on unzoomed portrait video or tap the camera name to switch cameras. In live view, the picker shows live previews and opens the new camera live. During replay, it pauses at the displayed frame and shows other cameras at that same instant. Switching preserves the replay time and any manual pause. Cameras without previews remain selectable.
- Swipe left with one finger on unzoomed video for the next camera, or right for the previous one. The list wraps and replay keeps the selected time.
- Pinch the video to zoom, drag to pan, or double-tap to reset. Tap **Full screen** to match the screen orientation to the decoded video. **Exit** or Back restores the previous orientation policy.
- Tap the timeline to seek. Pinch to zoom and drag to pan. Fullscreen shares the same zoom and position for that day. Its vertical timeline runs from earlier at the top to later at the bottom. The timeline uses spare space beside the video and turns the labels sideways on narrow screens. Touch the time labels or the track. Choose **Playback settings → Fullscreen timeline → Left** or **Right** (default). Tap the date to choose a day and enter local time. Type `140520` for `14:05:20` or `1405` for `14:05`. The picker also accepts times with colons. Mint marks recordings and orange marks alarm recordings.
- **Fine search** · Hold the timeline until you feel a vibration and the timeline zooms in 2× from your current scale. Hold near the playhead to adjust the current time. Drag left for earlier or right for later. In fullscreen, drag up for earlier or down for later. Swipe quickly to cover minutes, then slow down for one-second steps. Release to play the selected time at the previous timeline scale. A second finger cancels the selection.
- **Snap** saves the displayed video surface as a PNG in Pictures/QVR Play. **Copy** puts the same frame on the clipboard for apps that accept pasted images. It uses a temporary PNG in private cache and skips the gallery. **Save last 30s** remuxes recorded video ending at the displayed time to Movies/QVR Play. Clip boundaries depend on the recorder’s keyframes and recording availability.

The preview uses direct QVR streams. There is no HLS fallback. On recorders without recording intervals, use the date and time picker. Event access depends on recorder permissions. With no visible cameras the Android client currently displays an empty camera list.

## Saved logins

The app keeps up to eight recent recorders. Password storage is opt-in. The app encrypts each password with AES-GCM using an Android Keystore key and binds the ciphertext to the exact host and username. **Forget** removes the entry. Android backup and device transfer exclude these preferences.

Certificate verification is on by default. **Allow untrusted certificate for this recorder** is remembered for that host and username after a successful login, independently of password storage. Existing entries default to verification until you opt in. It permits an impersonator to obtain the password and video. Only enable it on a trusted network. This preview does not pin certificates.

## Build on Linux x86-64

Use Git, Python 3, JDK 17, Rust 1.98.1 with rustup, and Android SDK command-line tools. Set `ANDROID_HOME` to the SDK directory. To keep it local, use `target/android/sdk` under the repository root. Review and accept the Android SDK licenses when prompted by sdkmanager.

```sh
rustup toolchain install 1.98.1 --profile minimal --target aarch64-linux-android
export RUSTUP_TOOLCHAIN=1.98.1
"$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager" "platform-tools" "platforms;android-35" "build-tools;35.0.0" "ndk;27.3.13750724"
android/build.sh testDebugUnitTest lintDebug assembleDebug
```

Run from the repository root. The Gradle wrapper downloads the pinned Gradle distribution. The build invokes Cargo with the NDK linker and packages the ARM64 library. The Android crate has its own lockfile and uses `src/qvr` by path. No desktop Qt or FFmpeg build is required.

Android requires the same signing key to install updates in place. Local builds with the project-local SDK default to `target/android/user/debug.keystore`. Cleaning that directory removes the local debug key. Use a separate persistent signing key for distribution. Never commit signing keys.
