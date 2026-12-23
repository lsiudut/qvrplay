# Preview builds

The two files under `.github/workflows/` run independently. Each asks GitHub for a fresh Ubuntu runner with read access to the repository. Neither publishes a release or pushes commits.

| Workflow | What it checks | Download |
| --- | --- | --- |
| [Android preview](../.github/workflows/android.yml) | Gradle unit tests, lint, APK signature and presence of the ARM64 Rust library | `qvrplay-android-arm64` |
| [Linux AppImage](../.github/workflows/linux.yml) | Rust tests, desktop entry and four-camera offline playback from the extracted AppImage | `qvrplay-linux-x86_64` |

## Run and inspect a build

1. A pull request or push to `main` starts the workflows whose `paths` match the changed files. For example, changing `src/qvr/` runs both. A README edit alone runs neither.
2. Once the workflows are on the default branch, you can also open **Actions**, choose a workflow and select **Run workflow** to build a branch manually.
3. Open a run to see its steps and logs. A successful run offers a ZIP under **Artifacts** at the bottom of the summary. Extract it before using the files.

The Android APK is a debug build for ARM64 phones. A fresh runner can generate a different signing key each time. Android may refuse an in-place update, and uninstalling removes saved app data. Use a persistent private signing key before offering regular updates. The workflow needs no signing secrets.

On Linux, open a terminal in the extracted artifact directory and run

```sh
sha256sum -c SHA256SUMS
chmod +x QVRPlay-x86_64.AppImage
./QVRPlay-x86_64.AppImage --demo
```

Omit `--demo` to connect to a recorder. If FUSE is unavailable, use `./QVRPlay-x86_64.AppImage --appimage-extract-and-run --demo`.

## Build locally

Follow the [Android instructions](../android/README.md#build-on-linux-x86-64) for the APK. For the AppImage, run these commands from the repository root on x86-64 Linux. Use a fresh work directory for each build.

```sh
mkdir -p target
work=$(mktemp -d "$PWD/target/appimage.XXXXXX")
podman build -t qvrplay-builder -f ci/appimage/Containerfile ci/appimage
podman run --rm --userns=keep-id -v "$PWD:/source:ro" -v "$work:/work" \
  qvrplay-builder bash /source/ci/appimage/build.sh
ls -lh "$work/out"
```

The GitHub runner uses Docker with the same container recipe. [build.sh](appimage/build.sh) checks downloaded archives against [sources.txt](appimage/sources.txt), builds FFmpeg and links QVR Play. [package.sh](appimage/package.sh) assembles the image and checks playback without a recorder.

The Linux preview targets Debian 12 or newer compatible desktops with glibc 2.36+, system graphics drivers, fonts, X11 or Wayland and PulseAudio client libraries. Qt 6.8.3 and FFmpeg 7.1.6 travel with the app. VA-API and VDPAU decoding are compiled in. The Qt 6.12 DMA-BUF display path is unavailable in this build. The smoke test uses software decoding. ONNX Runtime and models are separate downloads.

Before public releases, review third-party redistribution requirements, including corresponding sources. The image includes notices, Qt software bills of materials and the build recipe under `usr/share/doc/qvrplay`.
