fn main() {
    println!("cargo:rerun-if-changed=decoder.c");
    let mut build = cc::Build::new();
    for lib in ["libavcodec", "libavutil", "libswscale", "libavformat"] {
        build.includes(pkg_config::probe_library(lib).unwrap().include_paths);
    }
    build.file("decoder.c").compile("headless_media");
}
