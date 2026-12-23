#!/usr/bin/env bash
# Called by Gradle on a Linux x86_64 host.
set -euo pipefail
cd "$(dirname "$0")/.."
ndk="${ANDROID_HOME:?Set ANDROID_HOME to your SDK}/ndk/$1"
tools="$ndk/toolchains/llvm/prebuilt/linux-x86_64/bin"
export CC_aarch64_linux_android="$tools/aarch64-linux-android29-clang"
export AR_aarch64_linux_android="$tools/llvm-ar"
export CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER="$CC_aarch64_linux_android"
export CARGO_TARGET_AARCH64_LINUX_ANDROID_RUSTFLAGS="${CARGO_TARGET_AARCH64_LINUX_ANDROID_RUSTFLAGS:-} -C link-arg=-Wl,-z,max-page-size=16384"
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$PWD/../target/android/rust}"
cargo build --manifest-path native/Cargo.toml --release --locked --target aarch64-linux-android
install -Dm755 "$CARGO_TARGET_DIR/aarch64-linux-android/release/libqvrplay_android.so" \
    build/rust/arm64-v8a/libqvrplay_android.so
