use std::process::{Command, Output};

fn cli(args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_xyz-axi"))
        .args(args)
        .output()
        .expect("run xyz-axi")
}

#[test]
fn version_aliases() {
    for flag in ["-v", "-V", "--version"] {
        let output = cli(&[flag]);
        assert!(output.status.success());
        assert_eq!(output.stdout, b"1.0.0\n");
        assert!(output.stderr.is_empty());
    }
}

#[test]
fn unknown_flag_is_recoverable_in_json() {
    let output = cli(&["auth", "--oops", "--format", "json"]);
    assert_eq!(output.status.code(), Some(2));
    assert!(output.stderr.is_empty());
    let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(value["code"], "VALIDATION_ERROR");
    assert!(value["error"].as_str().unwrap().contains("--oops"));
    assert!(value["help"].as_str().unwrap().contains("--format"));
}

#[test]
fn login_requires_a_terminal() {
    let output = cli(&["auth", "login", "--format", "json"]);
    assert_eq!(output.status.code(), Some(1));
    let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(value["code"], "TTY_REQUIRED");
    assert!(
        value["help"]
            .as_str()
            .unwrap()
            .contains("xyz-axi auth login")
    );
}

#[test]
fn offline_login_reports_invocation_scope() {
    let output = cli(&["auth", "login", "--offline", "--format", "json"]);
    assert!(output.status.success());
    let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(value["mode"], "offline");
    assert_eq!(value["scope"], "invocation");
    assert_eq!(value["status"], "session_established");
}

#[cfg(unix)]
#[test]
fn closed_stdout_is_success() {
    use std::os::fd::FromRawFd;
    use std::process::Stdio;
    let mut fds = [0; 2];
    assert_eq!(unsafe { libc::pipe(fds.as_mut_ptr()) }, 0);
    let reader = unsafe { std::fs::File::from_raw_fd(fds[0]) };
    let writer = unsafe { std::fs::File::from_raw_fd(fds[1]) };
    drop(reader);
    let status = Command::new(env!("CARGO_BIN_EXE_xyz-axi"))
        .arg("--help")
        .stdout(Stdio::from(writer))
        .status()
        .unwrap();
    assert!(status.success());
}

#[cfg(unix)]
#[test]
fn non_utf8_argument_is_structured_error() {
    use std::os::unix::ffi::OsStringExt;
    let output = Command::new(env!("CARGO_BIN_EXE_xyz-axi"))
        .arg(std::ffi::OsString::from_vec(vec![0xff]))
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(2));
    assert!(output.stderr.is_empty());
    let stdout = String::from_utf8(output.stdout).unwrap();
    assert!(stdout.contains("VALIDATION_ERROR"));
    assert!(stdout.contains("xyz-axi --help"));
}

#[test]
fn duplicate_format_is_rejected_in_toon() {
    let output = cli(&["--format", "json", "--format", "toon"]);
    assert_eq!(output.status.code(), Some(2));
    let text = String::from_utf8(output.stdout).unwrap();
    assert!(text.contains("code: VALIDATION_ERROR"));
    assert!(text.contains("--format may be specified only once"));
}

#[test]
fn unknown_flag_after_valid_login_flag_is_named() {
    let output = cli(&[
        "auth",
        "login",
        "--replace",
        "--surprise",
        "--format",
        "json",
    ]);
    assert_eq!(output.status.code(), Some(2));
    let json: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(json["error"], "Unknown or unsupported argument: --surprise");
    assert!(json["help"].as_str().unwrap().contains("--replace"));
}

#[test]
fn authentication_errors_do_not_echo_secret_values() {
    for args in [
        vec![
            "auth",
            "login",
            "--access-token=secret-token",
            "--format",
            "json",
        ],
        vec!["auth", "status", "secret-token", "--format", "json"],
    ] {
        let output = cli(&args);
        assert_eq!(output.status.code(), Some(2));
        assert!(
            !String::from_utf8(output.stdout)
                .unwrap()
                .contains("secret-token")
        );
    }
}

#[test]
fn version_and_invalid_combinations_are_consistent() {
    for flag in ["--version", "-v", "-V"] {
        let output = cli(&[flag, "--format", "json"]);
        assert_eq!(output.stdout, b"1.0.0\n");
        assert!(output.status.success());
    }
    for args in [
        vec!["auth"],
        vec!["auth", "login", "--offline", "--replace"],
        vec!["--help", "--wrong"],
    ] {
        let output = cli(&args);
        assert_eq!(output.status.code(), Some(2));
        let text = String::from_utf8(output.stdout).unwrap();
        if args.contains(&"--wrong") {
            assert!(text.contains("--wrong"));
        }
    }
}

#[test]
fn extra_argument_after_version_is_named() {
    for flag in ["--version", "-v", "-V"] {
        let output = cli(&[flag, "--wrong", "--format", "json"]);
        assert_eq!(output.status.code(), Some(2));
        let json: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(json["error"], "Unknown or unsupported argument: --wrong");
    }
}
