use crate::hooks::{self, Action};
use serde_json::json;

#[test]
fn managed_hook_install_is_idempotent_and_repairs_path() {
    let existing = json!({"model":"example","hooks":{"SessionStart":[{"matcher":"","hooks":[{"type":"command","command":"other-tool"}]}]}});
    let first = hooks::shell_command("/first/xyz-axi").unwrap();
    let second = hooks::shell_command("/new path/xyz-axi").unwrap();
    let (installed, changed) = hooks::edit_json(&existing, Action::Install, &first).unwrap();
    assert!(changed);
    assert_eq!(
        installed["hooks"]["SessionStart"][0]["hooks"][0]["command"],
        "other-tool"
    );
    let (again, changed) = hooks::edit_json(&installed, Action::Install, &first).unwrap();
    assert!(!changed);
    assert_eq!(again, installed);
    let (repaired, changed) = hooks::edit_json(&installed, Action::Install, &second).unwrap();
    assert!(changed);
    assert_eq!(
        repaired["hooks"]["SessionStart"][1]["hooks"][0]["command"],
        second
    );
    let (removed, changed) = hooks::edit_json(&repaired, Action::Uninstall, "").unwrap();
    assert!(changed);
    assert_eq!(removed, existing);
}

#[test]
fn codex_features_preserve_other_configuration_and_reject_invalid_toml() {
    let source = "model = \"example\"\n\n[features]\nother = true\nhooks = false\n";
    let (updated, changed) = hooks::edit_codex_config(source).unwrap();
    assert!(changed);
    assert!(updated.contains("other = true"));
    assert!(updated.contains("hooks = true"));
    assert!(!hooks::edit_codex_config(&updated).unwrap().1);
    assert!(hooks::edit_codex_config("[features\n").is_err());
}

#[test]
fn broken_hook_shape_is_not_overwritten() {
    let bad = json!({"hooks":{"SessionStart":"bad"}});
    assert!(hooks::edit_json(&bad, Action::Install, "xyz-axi").is_err());
    let empty = json!({"hooks":{"SessionStart":[{"matcher":"other", "hooks":[]}]}});
    let (unchanged, changed) = hooks::edit_json(&empty, Action::Uninstall, "").unwrap();
    assert!(!changed);
    assert_eq!(unchanged, empty);
}

#[cfg(unix)]
#[test]
fn synthetic_session_hook_invokes_context_command() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    let executable = dir.path().join("fixture tool");
    std::fs::write(
        &executable,
        "#!/bin/sh\nprintf 'synthetic home context\\n'\n",
    )
    .unwrap();
    std::fs::set_permissions(&executable, std::fs::Permissions::from_mode(0o755)).unwrap();
    let command = hooks::shell_command(executable.to_str().unwrap()).unwrap();
    let (settings, _) = hooks::edit_json(&json!({}), Action::Install, &command).unwrap();
    let hook = settings["hooks"]["SessionStart"][0]["hooks"][0]["command"]
        .as_str()
        .unwrap();
    let output = std::process::Command::new("sh")
        .args(["-c", hook])
        .output()
        .unwrap();
    assert!(output.status.success());
    assert_eq!(output.stdout, b"synthetic home context\n");
}

#[test]
fn uninstall_keeps_unrelated_group_metadata() {
    let command = hooks::shell_command("/first/xyz-axi").unwrap();
    let original = json!({"hooks":{"SessionStart":[{"matcher":"", "custom":"keep", "hooks":[{"type":"command", "command":command}]}]}});
    let (updated, changed) = hooks::edit_json(&original, Action::Uninstall, "").unwrap();
    assert!(changed);
    assert_eq!(updated["hooks"]["SessionStart"][0]["custom"], "keep");
    assert_eq!(updated["hooks"]["SessionStart"][0]["hooks"], json!([]));
}

#[test]
fn installation_and_removal_leave_user_wrappers_untouched() {
    let wrapper = json!({"hooks":{"SessionStart":[{"matcher":"", "note":"keep", "hooks":[{"type":"command","command":"my-wrapper --xyz-axi-ambient-context --xyz-axi-managed-hook"}]}]}});
    let command = hooks::shell_command("/first/xyz-axi").unwrap();
    let (installed, changed) = hooks::edit_json(&wrapper, Action::Install, &command).unwrap();
    assert!(changed);
    assert_eq!(
        installed["hooks"]["SessionStart"][0],
        wrapper["hooks"]["SessionStart"][0]
    );
    let (removed, changed) = hooks::edit_json(&installed, Action::Uninstall, "").unwrap();
    assert!(changed);
    assert_eq!(removed, wrapper);
}

#[test]
fn reinstall_preserves_later_user_hooks_and_owned_entry_metadata() {
    let command = hooks::shell_command("/first/xyz-axi").unwrap();
    let (mut config, _) = hooks::edit_json(&json!({}), Action::Install, &command).unwrap();
    config["hooks"]["SessionStart"][0]["hooks"][0]["custom"] = json!("keep");
    config["hooks"]["SessionStart"]
        .as_array_mut()
        .unwrap()
        .push(json!({"matcher":"", "hooks":[{"type":"command", "command":"user-tool"}]}));
    let (again, changed) = hooks::edit_json(&config, Action::Install, &command).unwrap();
    assert!(!changed);
    assert_eq!(again, config);
}
