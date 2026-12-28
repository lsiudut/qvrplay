use std::{env, path::PathBuf, process::Command};

fn sdk(name: &str) -> PathBuf {
    println!("cargo:rerun-if-env-changed={name}");
    let path = PathBuf::from(
        env::var_os(name).unwrap_or_else(|| panic!("Set {name} (see docs/windows.md)")),
    );
    assert!(
        path.join("lib").is_dir() && path.join("include").is_dir(),
        "Invalid SDK root for {name}"
    );
    path
}

fn windows(build: &mut cc::Build) {
    let qt = sdk("QVRPLAY_QT_DIR");
    let ffmpeg = sdk("QVRPLAY_FFMPEG_DIR");
    for root in [&qt, &ffmpeg] {
        build.include(root.join("include"));
        println!(
            "cargo:rustc-link-search=native={}",
            root.join("lib").display()
        );
    }
    build.define("NOMINMAX", None);
    for module in [
        "Quick",
        "Widgets",
        "Multimedia",
        "Qml",
        "Gui",
        "Network",
        "Core",
    ] {
        build.include(qt.join("include").join(format!("Qt{module}")));
    }
}

fn version() {
    println!("cargo:rerun-if-env-changed=QVRPLAY_VERSION");
    if let Ok(value) = env::var("QVRPLAY_VERSION") {
        assert!(
            !value.is_empty()
                && value
                    .bytes()
                    .all(|c| c.is_ascii_alphanumeric() || b".+-".contains(&c))
        );
        println!("cargo:rustc-env=QVRPLAY_VERSION={value}");
    } else if std::path::Path::new(".git").exists() {
        println!("cargo:rerun-if-changed=tools/version.py");
        let output = Command::new("python3")
            .args(["tools/version.py", "--cargo"])
            .output()
            .expect("Install Python 3 to resolve the Git version");
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        print!("{}", String::from_utf8(output.stdout).unwrap());
    } else {
        println!(
            "cargo:rustc-env=QVRPLAY_VERSION={}-dev.0+unknown",
            env!("CARGO_PKG_VERSION")
        );
    }
}

fn main() {
    version();
    println!("cargo:rerun-if-changed=ui/mcp.h");
    println!("cargo:rerun-if-changed=ui/bridge.cpp");
    println!("cargo:rerun-if-changed=ui/decoder.cpp");
    println!("cargo:rerun-if-changed=src/client/scan.h");
    println!("cargo:rerun-if-changed=ui/mux.cpp");
    println!("cargo:rerun-if-changed=ui/video_buffer.h");
    println!("cargo:rerun-if-env-changed=QVRPLAY_NO_PRIVATE_QT");
    let out = env::var("OUT_DIR").unwrap();
    // moc runs on the build host, even when the Qt libraries target Windows.
    println!("cargo:rerun-if-env-changed=QVRPLAY_MOC");
    let moc = env::var_os("QVRPLAY_MOC")
        .map(PathBuf::from)
        .unwrap_or_else(|| {
            let dir = Command::new("qmake6")
                .args(["-query", "QT_HOST_LIBEXECS"])
                .output()
                .expect("Install Qt 6 development tools or set QVRPLAY_MOC");
            assert!(dir.status.success(), "Cannot find Qt host tools");
            PathBuf::from(String::from_utf8_lossy(&dir.stdout).trim()).join("moc")
        });
    let mut build = cc::Build::new();
    let mut moc = Command::new(moc);
    if cfg!(feature = "smoke") {
        moc.arg("-DQVRPLAY_SMOKE");
        build.define("QVRPLAY_SMOKE", None);
    }
    assert!(
        moc.args(["ui/bridge.cpp", "-o", &format!("{out}/bridge.moc")])
            .status()
            .unwrap()
            .success()
    );
    build.cpp(true).std("c++17").include(out);
    let is_windows = env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("windows");
    if is_windows {
        windows(&mut build);
    } else {
        unix_libraries(&mut build);
    }
    build
        .file("ui/bridge.cpp")
        .file("ui/decoder.cpp")
        .file("ui/mux.cpp")
        .compile("native");
    if is_windows {
        // MinGW resolves import archives in order, after the bridge references them.
        for lib in [
            "Qt6Widgets",
            "Qt6Quick",
            "Qt6Multimedia",
            "Qt6Qml",
            "Qt6Gui",
            "Qt6Network",
            "Qt6Core",
            "avformat",
            "avcodec",
            "swscale",
            "avutil",
        ] {
            println!("cargo:rustc-link-lib=dylib={lib}");
        }
    }
}

fn unix_libraries(build: &mut cc::Build) {
    for name in [
        "Qt6Widgets",
        "Qt6Quick",
        "Qt6Multimedia",
        "Qt6Network",
        "libavformat",
        "libavcodec",
        "libavutil",
        "libswscale",
    ] {
        build.includes(pkg_config::probe_library(name).unwrap().include_paths);
    }
    // DMA-BUF texture import currently needs the version-matched Qt 6.12
    // private headers. Keep the public Qt path for other distributions.
    if env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("linux")
        && env::var_os("QVRPLAY_NO_PRIVATE_QT").is_none()
    {
        let qt = pkg_config::Config::new()
            .cargo_metadata(false)
            .probe("Qt6Multimedia")
            .unwrap();
        for base in qt.include_paths {
            let dir = |name: &str| base.join(name).join(&qt.version);
            let config = dir("QtMultimedia").join("QtMultimedia/private/qtmultimedia-config_p.h");
            if qt.version.starts_with("6.12.")
                && dir("QtCore").is_dir()
                && dir("QtGui").is_dir()
                && std::fs::read_to_string(config)
                    .is_ok_and(|s| s.contains("#define QT_FEATURE_linux_dmabuf 1"))
                && dir("QtMultimedia")
                    .join("QtMultimedia/private/qdmabufvideobuffer_p.h")
                    .is_file()
            {
                for name in ["QtCore", "QtGui", "QtMultimedia"] {
                    build.include(dir(name)).include(dir(name).join(name));
                }
                build.define("QVRPLAY_DMABUF", None);
                break;
            }
        }
    }
}
