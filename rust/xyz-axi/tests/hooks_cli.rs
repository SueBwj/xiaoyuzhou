use std::process::Command;

#[test]
fn explicit_hooks_commands_only_change_scratch_configuration() {
    let home = tempfile::tempdir().unwrap();
    let project = tempfile::tempdir().unwrap();
    let run = |args: &[&str]| {
        Command::new(env!("CARGO_BIN_EXE_xyz-axi"))
            .args(args)
            .env("HOME", home.path())
            .env("USERPROFILE", home.path())
            .env_remove("CLAUDE_CONFIG_DIR")
            .env_remove("CODEX_HOME")
            .current_dir(project.path())
            .output()
            .unwrap()
    };
    let install = run(&[
        "setup", "hooks", "install", "--scope", "project", "--format", "json",
    ]);
    assert!(
        install.status.success(),
        "{}",
        String::from_utf8_lossy(&install.stdout)
    );
    let value: serde_json::Value = serde_json::from_slice(&install.stdout).unwrap();
    assert_eq!(value["changed"], true);
    assert!(project.path().join(".claude/settings.json").is_file());
    assert!(project.path().join(".codex/hooks.json").is_file());
    assert!(
        project
            .path()
            .join(".opencode/plugins/axi-xyz-axi.js")
            .is_file()
    );
    assert!(home.path().join(".codex/config.toml").is_file());
    let again = run(&[
        "setup", "hooks", "install", "--scope", "project", "--format", "json",
    ]);
    assert_eq!(
        serde_json::from_slice::<serde_json::Value>(&again.stdout).unwrap()["changed"],
        false
    );
    let status = run(&[
        "setup", "hooks", "status", "--scope", "project", "--format", "json",
    ]);
    assert!(status.status.success());
    assert_eq!(
        serde_json::from_slice::<serde_json::Value>(&status.stdout).unwrap()["claude_installed"],
        true
    );
    let remove = run(&[
        "setup",
        "hooks",
        "uninstall",
        "--scope",
        "project",
        "--format",
        "json",
    ]);
    assert!(remove.status.success());
    assert!(
        !project
            .path()
            .join(".opencode/plugins/axi-xyz-axi.js")
            .exists()
    );
}
