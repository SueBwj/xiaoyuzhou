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
            .env_remove("OPENCODE_CONFIG_DIR")
            .env_remove("XDG_CONFIG_HOME")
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

#[test]
fn user_scope_uses_client_environment_directories() {
    let home = tempfile::tempdir().unwrap();
    let claude = tempfile::tempdir().unwrap();
    let codex = tempfile::tempdir().unwrap();
    let project = tempfile::tempdir().unwrap();
    let run = |action: &str| {
        Command::new(env!("CARGO_BIN_EXE_xyz-axi"))
            .args([
                "setup", "hooks", action, "--scope", "user", "--format", "json",
            ])
            .env("HOME", home.path())
            .env("USERPROFILE", home.path())
            .env("CLAUDE_CONFIG_DIR", claude.path())
            .env("CODEX_HOME", codex.path())
            .env_remove("OPENCODE_CONFIG_DIR")
            .env_remove("XDG_CONFIG_HOME")
            .current_dir(project.path())
            .output()
            .unwrap()
    };
    let result = run("install");
    assert!(
        result.status.success(),
        "{}",
        String::from_utf8_lossy(&result.stdout)
    );
    assert!(claude.path().join("settings.json").is_file());
    assert!(codex.path().join("hooks.json").is_file());
    assert!(codex.path().join("config.toml").is_file());
    assert!(!home.path().join(".claude/settings.json").exists());
    let status = run("status");
    let value: serde_json::Value = serde_json::from_slice(&status.stdout).unwrap();
    assert_eq!(value["claude_installed"], true);
    assert_eq!(value["codex_installed"], true);
    assert!(run("uninstall").status.success());
}

#[test]
fn opencode_user_scope_respects_explicit_and_xdg_directories() {
    for explicit in [true, false] {
        let home = tempfile::tempdir().unwrap();
        let opencode = tempfile::tempdir().unwrap();
        let xdg = tempfile::tempdir().unwrap();
        let project = tempfile::tempdir().unwrap();
        let run = |action: &str| {
            let mut command = Command::new(env!("CARGO_BIN_EXE_xyz-axi"));
            command
                .args([
                    "setup", "hooks", action, "--scope", "user", "--format", "json",
                ])
                .env("HOME", home.path())
                .env("USERPROFILE", home.path())
                .env_remove("CLAUDE_CONFIG_DIR")
                .env_remove("CODEX_HOME")
                .env("XDG_CONFIG_HOME", xdg.path())
                .current_dir(project.path());
            if explicit {
                command.env("OPENCODE_CONFIG_DIR", opencode.path());
            } else {
                command.env_remove("OPENCODE_CONFIG_DIR");
            }
            command.output().unwrap()
        };
        let file = if explicit {
            opencode.path().join("plugins/axi-xyz-axi.js")
        } else {
            xdg.path().join("opencode/plugins/axi-xyz-axi.js")
        };
        assert!(run("install").status.success());
        assert!(file.is_file());
        let status: serde_json::Value = serde_json::from_slice(&run("status").stdout).unwrap();
        assert_eq!(status["opencode_installed"], true);
        assert!(run("uninstall").status.success());
        assert!(!file.exists());
    }
}
