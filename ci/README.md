# Builds and releases

A push to `main` or a pull request runs the builds affected by the changed paths. To run one manually, open **Actions**, select a platform and choose **Run workflow**. Download the artifact ZIP from the run summary within seven days. Extract the outer ZIP to get the platform package.

| Workflow | Checks | Preview |
| --- | --- | --- |
| [Linux](../.github/workflows/linux.yml) | Rust tests, four-camera playback, bundled ONNX Runtime, embedded version | x86-64 AppImage |
| [Windows](../.github/workflows/windows.yml) | MinGW cross-build, DLL dependencies, ZIP integrity, embedded version, ONNX Runtime initialization on Windows | Experimental unsigned x64 ZIP |
| [Android](../.github/workflows/android.yml) | Unit tests, lint, ARM64 library, version, debug signature | ARM64 debug APK |

## Configure releases once

1. Allow GitHub-authored actions in **Settings → Actions → General**. Keep the default token read-only. Only the publishing job requests `contents: write`.
2. In **Settings → Rules → Rulesets**, restrict creation, updates and deletion of `v*` tags to trusted maintainers. Tagged commits supply executable workflow code. Review them before tagging.
3. In **Settings → Environments**, create `android-release`. Under deployment branches and tags select **Selected branches and tags** and add a **tag** rule for `v*`. Leave required reviewers off for automatic publication.
4. Choose one permanent Android signing key. Keep a secure backup of the keystore and passwords away from the checkout. For a new key run the following in a private directory. Enter a strong password when prompted.

```sh
keytool -genkeypair -storetype PKCS12 -keystore qvrplay.p12 -alias qvrplay \
  -keyalg RSA -keysize 4096 -validity 12000
```

Add these **environment secrets** to `android-release`. With GitHub CLI authenticated, run the following from the repository, adjusting the path. Enter the same password at both prompts for the PKCS12 key above.

```sh
base64 -w0 /private/path/qvrplay.p12 | gh secret set ANDROID_KEYSTORE_BASE64 --env android-release
gh secret set ANDROID_KEY_ALIAS --env android-release --body qvrplay
gh secret set ANDROID_KEYSTORE_PASSWORD --env android-release
gh secret set ANDROID_KEY_PASSWORD --env android-release
```

Release signing runs on a separate runner after the Android build. Missing secrets stop publication. Sideloaded APK updates require the same signing identity. Switching from a debug build may require uninstalling once, which deletes local settings. Compare the signer SHA-256 fingerprint in the signing log with `keytool -list -v -keystore qvrplay.p12`.

## Publish a version

Only a newly pushed version tag starts [Publish release](../.github/workflows/release.yml). First merge the workflows and your changes into `main`, push and check the preview builds. Choose a [newer version tag](../docs/versioning.md). No Cargo version edit is required. For example, on a clean release commit run

```sh
git tag -a v0.2.0 -m 'QVR Play 0.2.0'
python3 tools/version.py --check-tag v0.2.0 && git push upstream refs/tags/v0.2.0
```

Try `v0.2.0-rc.1` first for a public pre-release excluded from Latest. Use a new commit for the final tag. All three builds run in parallel. After all checks and signing succeed, GitHub CLI uploads the AppImage, Windows ZIP, signed APK and combined `SHA256SUMS` to a draft and publishes with generated release notes. The CLI uses the workflow token. No personal token is needed in CI.

For transient failures use **Re-run failed jobs** on the original tag run while its artifacts are available. Inspect Releases first if publication was interrupted. Clean up any abandoned draft for that tag before retrying. Keep published tags fixed and use a new version for code fixes. Run `ci/test-publish.sh` to test the publication checks offline.

## Try a Linux build

On Linux, open a terminal in the extracted artifact directory and run

```sh
sha256sum -c SHA256SUMS
chmod +x QVRPlay-*-x86_64.AppImage
./QVRPlay-*-x86_64.AppImage --demo
```

Omit `--demo` to connect to a recorder. If FUSE is unavailable, use `./QVRPlay-*-x86_64.AppImage --appimage-extract-and-run --demo`.

## Build locally

Follow the [Android instructions](../android/README.md#build-on-linux-x86-64) for the APK. For the AppImage, run these commands from the repository root on x86-64 Linux. Use a fresh work directory for each build.

```sh
mkdir -p target
work=$(mktemp -d "$PWD/target/appimage.XXXXXX")
podman build -t qvrplay-builder -f ci/appimage/Containerfile ci/appimage
podman run --rm --userns=keep-id -e "QVRPLAY_VERSION=$(python3 tools/version.py)" -v "$PWD:/source:ro" -v "$work:/work" \
  qvrplay-builder bash /source/ci/appimage/build.sh
ls -lh "$work/out"
```

The GitHub runner uses Docker with the same container recipe. [build.sh](appimage/build.sh) checks downloaded archives against [sources.txt](appimage/sources.txt), builds FFmpeg and links QVR Play. [package.sh](appimage/package.sh) assembles the image and checks playback without a recorder.

The Linux preview targets Debian 12 or newer compatible desktops with glibc 2.36+, system graphics drivers, fonts, X11 or Wayland and PulseAudio client libraries. The image bundles the official Qt 6.12.1 Linux SDK runtime libraries and a matching FFmpeg 9.0.3 build with VA-API and VDPAU decoding. The AppImage also includes Microsoft's ONNX Runtime 1.32.0 CPU build and its license notices. Models remain optional downloads. See [local object detection](../docs/guide.md#local-object-detection) for runtime overrides.

The package test starts a session builder through the extracted launcher and checks that the process mapped the bundled runtime. To also run inference locally, mount a trusted YOLO model into the builder and set `QVRPLAY_TEST_MODEL` to its path inside the container. The test model stays outside the AppImage.

### Verify DMA-BUF display

The build checks that the executable links to Qt's DMA-BUF texture importer. The launcher prefers the host VA-API and VDPAU loaders so they match the installed drivers, with Debian loaders bundled as a fallback. Keep the Qt private headers and runtime libraries at the same version when updating the SDK. The automated smoke test exercises the software fallback.

To test zero-copy display on a desktop with VA-API and OpenGL/EGL, run the demo from a writable directory and inspect the new entries in `qvrplay.log`.

```sh
QVRPLAY_VIDEO_STATS=1 ./QVRPlay-*-x86_64.AppImage --demo --debug
```

Look for `backend=VA-API` and `dmabuf=true` for the same job. If the driver cannot import the surface, playback can continue with a CPU transfer.

Before public releases, review third-party redistribution requirements, including corresponding sources. The image includes notices, Qt software bills of materials and the build recipe under `usr/share/doc/qvrplay`.
