use std::process::Command;

fn run(home: &std::path::Path, project: &std::path::Path, args: &[&str]) -> std::process::Output {
    Command::new(env!("CARGO_BIN_EXE_xyz-axi"))
        .args(args)
        .env_clear()
        .env("HOME", home)
        .env("USERPROFILE", home)
        .env("PATH", std::env::var_os("PATH").unwrap_or_default())
        .current_dir(project)
        .output()
        .unwrap()
}

#[test]
fn explicit_hooks_commands_only_change_scratch_configuration() {
    let home = tempfile::tempdir().unwrap();
    let project = tempfile::tempdir().unwrap();
    for scope in ["user", "project"] {
        let install = run(
            home.path(),
            project.path(),
            &[
                "setup", "hooks", "install", "--scope", scope, "--format", "json",
            ],
        );
        assert_eq!(install.status.code(), Some(1));
        let value: serde_json::Value = serde_json::from_slice(&install.stdout).unwrap();
        assert_eq!(value["code"], "HOOKS_UNAVAILABLE");
        assert_eq!(
            value["help"],
            format!(
                "Use xyz-axi setup hooks status --scope {scope} or xyz-axi setup hooks uninstall --scope {scope} to inspect or remove existing configuration"
            )
        );
        assert_eq!(std::fs::read_dir(home.path()).unwrap().count(), 0);
        assert_eq!(std::fs::read_dir(project.path()).unwrap().count(), 0);
    }
    let status = run(
        home.path(),
        project.path(),
        &[
            "setup", "hooks", "status", "--scope", "project", "--format", "json",
        ],
    );
    assert!(status.status.success());
    let value: serde_json::Value = serde_json::from_slice(&status.stdout).unwrap();
    assert_eq!(value["session_context_available"], false);
    let remove = run(
        home.path(),
        project.path(),
        &[
            "setup",
            "hooks",
            "uninstall",
            "--scope",
            "project",
            "--format",
            "json",
        ],
    );
    assert!(remove.status.success());
}

#[test]
fn unavailable_user_install_does_not_write_custom_claude_directory() {
    let home = tempfile::tempdir().unwrap();
    let project = tempfile::tempdir().unwrap();
    let claude = tempfile::tempdir().unwrap();
    let output = Command::new(env!("CARGO_BIN_EXE_xyz-axi"))
        .args([
            "setup", "hooks", "install", "--scope", "user", "--format", "json",
        ])
        .env_clear()
        .env("HOME", home.path())
        .env("USERPROFILE", home.path())
        .env("CLAUDE_CONFIG_DIR", claude.path())
        .current_dir(project.path())
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(1));
    assert!(!claude.path().join("settings.json").exists());
}

#[test]
fn unavailable_install_does_not_write_opencode_directories() {
    let home = tempfile::tempdir().unwrap();
    let project = tempfile::tempdir().unwrap();
    let opencode = tempfile::tempdir().unwrap();
    let xdg = tempfile::tempdir().unwrap();
    for explicit in [true, false] {
        let mut command = Command::new(env!("CARGO_BIN_EXE_xyz-axi"));
        command
            .args([
                "setup", "hooks", "install", "--scope", "user", "--format", "json",
            ])
            .env_clear()
            .env("HOME", home.path())
            .env("USERPROFILE", home.path())
            .env("XDG_CONFIG_HOME", xdg.path())
            .current_dir(project.path());
        if explicit {
            command.env("OPENCODE_CONFIG_DIR", opencode.path());
        }
        assert_eq!(command.output().unwrap().status.code(), Some(1));
        assert_eq!(std::fs::read_dir(opencode.path()).unwrap().count(), 0);
        assert_eq!(std::fs::read_dir(xdg.path()).unwrap().count(), 0);
    }
}
