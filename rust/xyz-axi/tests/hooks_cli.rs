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

#[cfg(unix)]
#[test]
fn existing_managed_entries_are_reported_and_removed_without_user_entries() {
    use serde_json::json;
    use std::fs;
    for mode in ["project", "explicit", "xdg"] {
        let root = tempfile::tempdir().unwrap();
        let home = root.path().join("home");
        let project = root.path().join("project");
        let claude = root.path().join("claude-custom");
        let codex = root.path().join("codex-custom");
        let xdg = root.path().join("xdg");
        let opencode = root.path().join("opencode-custom");
        fs::create_dir_all(&home).unwrap();
        fs::create_dir_all(&project).unwrap();
        let scope = if mode == "project" { "project" } else { "user" };
        let claude_file = if mode == "project" {
            project.join(".claude/settings.json")
        } else {
            claude.join("settings.json")
        };
        let codex_file = if mode == "project" {
            project.join(".codex/hooks.json")
        } else {
            codex.join("hooks.json")
        };
        let plugin_dir = match mode {
            "project" => project.join(".opencode/plugins"),
            "explicit" => opencode.join("plugins"),
            _ => xdg.join("opencode/plugins"),
        };
        let plugin = plugin_dir.join("axi-xyz-axi.js");
        let other_plugin = plugin_dir.join("other.js");
        for path in [&claude_file, &codex_file, &plugin] {
            fs::create_dir_all(path.parent().unwrap()).unwrap();
        }
        let command = "if [ \"$(command -v xyz-axi)\" -ef '/first/xyz-axi' ]; then xyz-axi --xyz-axi-ambient-context --xyz-axi-managed-hook; else '/first/xyz-axi' --xyz-axi-ambient-context --xyz-axi-managed-hook; fi # xyz-axi-managed:L2ZpcnN0L3h5ei1heGk=";
        let original = json!({"hooks":{"SessionStart":[{"matcher":"","hooks":[{"type":"command","command":command},{"type":"command","command":"user-hook"}]}]},"other":"preserved"});
        for path in [&claude_file, &codex_file] {
            fs::write(path, serde_json::to_vec(&original).unwrap()).unwrap();
        }
        fs::write(
            &plugin,
            "// xyz-axi managed ambient plugin\nexport default {}\n",
        )
        .unwrap();
        fs::write(&other_plugin, "export default {}\n").unwrap();
        let run = |action: &str| {
            let mut c = Command::new(env!("CARGO_BIN_EXE_xyz-axi"));
            c.args([
                "setup", "hooks", action, "--scope", scope, "--format", "json",
            ])
            .env_clear()
            .env("HOME", &home)
            .env("USERPROFILE", &home)
            .env("CLAUDE_CONFIG_DIR", &claude)
            .env("CODEX_HOME", &codex)
            .env("XDG_CONFIG_HOME", &xdg)
            .current_dir(&project);
            if mode == "explicit" {
                c.env("OPENCODE_CONFIG_DIR", &opencode);
            }
            c.output().unwrap()
        };
        let status = run("status");
        assert!(status.status.success());
        let value: serde_json::Value = serde_json::from_slice(&status.stdout).unwrap();
        for name in ["claude_installed", "codex_installed", "opencode_installed"] {
            assert_eq!(value[name], true, "{mode} {name}");
        }
        assert_eq!(value["session_context_available"], false);
        assert!(run("uninstall").status.success());
        for path in [&claude_file, &codex_file] {
            let value: serde_json::Value =
                serde_json::from_slice(&fs::read(path).unwrap()).unwrap();
            assert_eq!(value["other"], "preserved");
            assert_eq!(
                value["hooks"]["SessionStart"][0]["hooks"],
                json!([{"type":"command","command":"user-hook"}])
            );
        }
        assert!(!plugin.exists());
        assert_eq!(
            fs::read_to_string(&other_plugin).unwrap(),
            "export default {}\n"
        );
    }
}
