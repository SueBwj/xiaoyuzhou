use serde_json::Value;
use std::{fs, process::Command};

fn cli(args: &[&str]) -> (i32, Value) {
    let output = Command::new(env!("CARGO_BIN_EXE_xyz-axi"))
        .args(args)
        .args(["--format", "json"])
        .output()
        .unwrap();
    assert!(output.stderr.is_empty());
    (
        output.status.code().unwrap(),
        serde_json::from_slice(&output.stdout).unwrap(),
    )
}

#[test]
fn approved_plan_local_search_and_focused_help() {
    let dir = tempfile::tempdir().unwrap();
    let input = dir.path().join("speech.json");
    fs::write(&input, br#"[{"startMs":5200,"text":"ask what you can do for your country."},{"startMs":0,"text":"And so, my fellow Americans:"},{"startMs":5200,"text":"ask not what your country can do for you"}]"#).unwrap();
    let path = input.to_str().unwrap();
    let (status, view) = cli(&["transcript", "view", "--input", path]);
    assert_eq!(status, 0);
    assert_eq!(view["segments"][0]["text"], "And so, my fellow Americans:");
    let (status, empty) = cli(&["transcript", "search", "not present", "--input", path]);
    assert_eq!(status, 0);
    assert_eq!(empty["matches"], 0);
    assert_eq!(empty["segments"], serde_json::json!([]));
    for action in ["view", "search", "export"] {
        let (status, help) = cli(&["transcript", action, "--help"]);
        assert_eq!(status, 0);
        assert!(
            help["usage"]
                .as_str()
                .unwrap()
                .contains(&format!("transcript {action}"))
        );
    }
}

#[cfg(unix)]
#[test]
fn approved_private_export_is_nonoverwriting_and_rejects_symlink_input() {
    use std::os::unix::fs::{PermissionsExt, symlink};
    let dir = tempfile::tempdir().unwrap();
    let input = dir.path().join("speech.json");
    let link = dir.path().join("link.json");
    let output = dir.path().join("speech.md");
    fs::write(
        &input,
        br#"[{"startMs":0,"text":"And so, my fellow Americans:"}]"#,
    )
    .unwrap();
    symlink(&input, &link).unwrap();
    let (status, err) = cli(&["transcript", "view", "--input", link.to_str().unwrap()]);
    assert_eq!(status, 1);
    assert_eq!(err["code"], "LOCAL_IO_ERROR");
    let args = [
        "transcript",
        "export",
        "--input",
        input.to_str().unwrap(),
        "--output",
        output.to_str().unwrap(),
    ];
    let (status, _) = cli(&args);
    assert_eq!(status, 0);
    let first = fs::read(&output).unwrap();
    assert_eq!(first, b"[0 ms] And so, my fellow Americans:\n");
    assert_eq!(
        fs::metadata(&output).unwrap().permissions().mode() & 0o777,
        0o600
    );
    let (status, err) = cli(&args);
    assert_eq!(status, 1);
    assert_eq!(err["code"], "LOCAL_IO_ERROR");
    assert_eq!(fs::read(&output).unwrap(), first);
    assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 3);
}

#[test]
fn searches_single_dash_keywords_in_legacy_integral_timestamps() {
    let dir = tempfile::tempdir().unwrap();
    let input = dir.path().join("transcript.json");
    fs::write(
        &input,
        br#"[{"startMs":1e3,"text":"-match"},{"startMs":-0,"text":"earlier"}]"#,
    )
    .unwrap();
    let (status, value) = cli(&[
        "transcript",
        "search",
        "-match",
        "--input",
        input.to_str().unwrap(),
    ]);
    assert_eq!(status, 0);
    assert_eq!(value["matches"], 1);
    assert_eq!(
        value["segments"],
        serde_json::json!([{"start_ms": 1000, "text": "-match"}])
    );
}
