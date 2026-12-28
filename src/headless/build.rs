fn main() {
    println!("cargo:rerun-if-env-changed=QVRPLAY_VERSION");
    if std::env::var_os("QVRPLAY_VERSION").is_none() && std::path::Path::new("../../.git").exists()
    {
        let version = std::process::Command::new("python3")
            .args(["../../tools/version.py", "--cargo"])
            .output()
            .expect("Install Python 3 to resolve the Git version");
        assert!(
            version.status.success(),
            "{}",
            String::from_utf8_lossy(&version.stderr)
        );
        for line in String::from_utf8(version.stdout).unwrap().lines() {
            if let Some(path) = line.strip_prefix("cargo:rerun-if-changed=") {
                println!(
                    "cargo:rerun-if-changed={}",
                    std::path::Path::new("../..").join(path).display()
                );
            } else {
                println!("{line}");
            }
        }
    }
    println!("cargo:rerun-if-changed=../client/scan.h");
    println!("cargo:rerun-if-changed=decoder.c");
    let mut build = cc::Build::new();
    for lib in ["libavcodec", "libavutil", "libswscale", "libavformat"] {
        build.includes(pkg_config::probe_library(lib).unwrap().include_paths);
    }
    build.file("decoder.c").compile("headless_media");
}
