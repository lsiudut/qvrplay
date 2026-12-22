use std::{env, process::Command};

fn main() {
    println!("cargo:rerun-if-changed=ui/bridge.cpp");
    println!("cargo:rerun-if-changed=ui/decoder.cpp");
    println!("cargo:rerun-if-changed=ui/mux.cpp");
    println!("cargo:rerun-if-changed=ui/video_buffer.h");
    println!("cargo:rerun-if-env-changed=QVRPLAY_NO_PRIVATE_QT");
    let out = env::var("OUT_DIR").unwrap();
    let dir = Command::new("qmake6")
        .args(["-query", "QT_HOST_LIBEXECS"])
        .output()
        .expect("Install Qt 6 development tools");
    let moc = format!("{}/moc", String::from_utf8_lossy(&dir.stdout).trim());
    assert!(
        Command::new(moc)
            .args(["ui/bridge.cpp", "-o", &format!("{out}/bridge.moc")])
            .status()
            .unwrap()
            .success()
    );
    let mut build = cc::Build::new();
    build.cpp(true).std("c++17").include(out);
    for name in [
        "Qt6Quick",
        "Qt6Multimedia",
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
    build
        .file("ui/bridge.cpp")
        .file("ui/decoder.cpp")
        .file("ui/mux.cpp")
        .compile("native");
}
