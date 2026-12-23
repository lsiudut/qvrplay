#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
cache="$(cd .. && pwd)/target/android"
export ANDROID_HOME="${ANDROID_HOME:-$cache/sdk}"
if [[ -z "${JAVA_HOME:-}" && -d /usr/lib/jvm/java-17-openjdk ]]; then
    export JAVA_HOME=/usr/lib/jvm/java-17-openjdk
fi
# Use project-local caches when bootstrapped without changing the host tools.
if [[ -d "$cache/sdk" ]]; then
    export ANDROID_USER_HOME="${ANDROID_USER_HOME:-$cache/user}"
    export GRADLE_USER_HOME="${GRADLE_USER_HOME:-$cache/gradle}"
    export CARGO_HOME="${CARGO_HOME:-$cache/cargo}"
    sysroot="$cache/rust-std-$(rustc -V | cut -d' ' -f2)-aarch64-linux-android/rust-std-aarch64-linux-android"
    if [[ -d "$sysroot" ]]; then
        export CARGO_TARGET_AARCH64_LINUX_ANDROID_RUSTFLAGS="--sysroot=$sysroot"
    fi
fi
if [[ $# == 0 ]]; then set -- assembleDebug; fi
exec ./gradlew "$@"
