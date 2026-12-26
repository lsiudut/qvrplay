use std::process::Command;

#[test]
fn help_exits_before_viewer_logging_or_services_start() {
    let dir = tempfile::tempdir().unwrap();
    for args in [
        &["--help"][..],
        &["-h"],
        &["--demo", "--debug", "--help"],
        &["--mcp", "--help"],
        &["--events", "-h"],
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_qvrplay"))
            .args(args)
            .current_dir(dir.path())
            .env("QT_QPA_PLATFORM", "invalid")
            .output()
            .unwrap();
        assert!(output.status.success(), "{args:?}: {output:?}");
        let help = String::from_utf8(output.stdout).unwrap();
        assert!(help.contains("Usage: qvrplay"));
        for flag in ["--demo", "--debug", "--mcp", "--events", "--version"] {
            assert!(help.contains(flag), "{flag} missing from help");
        }
        assert_eq!(help.contains("--check-onnx"), cfg!(windows));
        assert!(!dir.path().join("qvrplay.log").exists());
    }
}
