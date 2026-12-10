use base64::{Engine as _, engine::general_purpose::STANDARD};
use serde_json::{Value, json};
use std::path::{Path, PathBuf};

const AMBIENT_FLAG: &str = "--xyz-axi-ambient-context --xyz-axi-managed-hook";

#[derive(Clone, Copy)]
pub enum Action {
    Install,
    Status,
    Uninstall,
}

fn managed_hook(hook: &Value) -> bool {
    if hook.get("type").and_then(Value::as_str) != Some("command") {
        return false;
    }
    let Some(command) = hook.get("command").and_then(Value::as_str) else {
        return false;
    };
    let (marker, windows) = if let Some(encoded) =
        command.strip_prefix("powershell.exe -NoProfile -NonInteractive -EncodedCommand ")
    {
        let Ok(bytes) = STANDARD.decode(encoded) else {
            return false;
        };
        if bytes.len() % 2 != 0 {
            return false;
        }
        let words: Vec<u16> = bytes
            .chunks_exact(2)
            .map(|p| u16::from_le_bytes([p[0], p[1]]))
            .collect();
        let Ok(script) = String::from_utf16(&words) else {
            return false;
        };
        let Some(line) = script
            .lines()
            .next()
            .and_then(|s| s.strip_prefix("# xyz-axi-managed:"))
        else {
            return false;
        };
        (line.to_owned(), true)
    } else {
        let Some((_, marker)) = command.rsplit_once(" # xyz-axi-managed:") else {
            return false;
        };
        (marker.to_owned(), false)
    };
    let Ok(bytes) = STANDARD.decode(marker) else {
        return false;
    };
    let Ok(executable) = String::from_utf8(bytes) else {
        return false;
    };
    shell_command_for(&executable, windows).is_ok_and(|expected| expected == command)
}

pub fn edit_json(
    input: &Value,
    action: Action,
    command: &str,
) -> Result<(Value, bool), &'static str> {
    let mut result = input.clone();
    let root = result.as_object_mut().ok_or("INVALID_CONFIG")?;
    if !root.contains_key("hooks") && !matches!(action, Action::Install) {
        return Ok((result, false));
    }
    let hooks = root
        .entry("hooks")
        .or_insert_with(|| json!({}))
        .as_object_mut()
        .ok_or("INVALID_CONFIG")?;
    if !hooks.contains_key("SessionStart") && !matches!(action, Action::Install) {
        return Ok((result, false));
    }
    let groups = hooks
        .entry("SessionStart")
        .or_insert_with(|| json!([]))
        .as_array_mut()
        .ok_or("INVALID_CONFIG")?;
    let desired = command.to_owned();
    let mut found = false;
    let mut remove_groups = Vec::new();
    for group in groups.iter_mut() {
        let removable_group = group
            .as_object()
            .is_some_and(|object| object.keys().all(|key| key == "matcher" || key == "hooks"));
        let entries = group
            .get_mut("hooks")
            .and_then(Value::as_array_mut)
            .ok_or("INVALID_CONFIG")?;
        if matches!(action, Action::Status) {
            found |= entries.iter().any(managed_hook);
            continue;
        }
        let previous_len = entries.len();
        entries.retain_mut(|entry| {
            if !managed_hook(entry) {
                return true;
            }
            if matches!(action, Action::Install) && !found {
                found = true;
                entry["command"] = Value::String(desired.clone());
                true
            } else {
                false
            }
        });
        remove_groups.push(previous_len != entries.len() && entries.is_empty() && removable_group);
    }
    if matches!(action, Action::Status) {
        return Ok((result, found));
    }
    let mut index = 0;
    groups.retain(|_| {
        let keep = !remove_groups[index];
        index += 1;
        keep
    });
    if matches!(action, Action::Install) && !found {
        groups.push(
            json!({"matcher":"","hooks":[{"type":"command","command":desired,"timeout":10}]}),
        );
    }
    let changed = result != *input;
    Ok((result, changed))
}

pub fn edit_codex_config(input: &str) -> Result<(String, bool), &'static str> {
    let mut doc = input
        .parse::<toml_edit::DocumentMut>()
        .map_err(|_| "INVALID_CONFIG")?;
    if doc.get("features").is_none() {
        doc["features"] = toml_edit::Item::Table(toml_edit::Table::new());
    }
    if let Some(table) = doc["features"].as_inline_table_mut() {
        if table.get("hooks").and_then(toml_edit::Value::as_bool) == Some(true) {
            return Ok((input.to_owned(), false));
        }
        if table
            .get("hooks")
            .is_some_and(|item| item.as_bool().is_none())
        {
            return Err("INVALID_CONFIG");
        }
        table.insert("hooks", toml_edit::Value::from(true));
        return Ok((doc.to_string(), true));
    }
    let table = doc["features"].as_table_mut().ok_or("INVALID_CONFIG")?;
    if table.get("hooks").and_then(toml_edit::Item::as_bool) == Some(true) {
        return Ok((input.to_owned(), false));
    }
    if table
        .get("hooks")
        .is_some_and(|item| item.as_bool().is_none())
    {
        return Err("INVALID_CONFIG");
    }
    table["hooks"] = toml_edit::value(true);
    Ok((doc.to_string(), true))
}

pub fn executable_path(exe: &Path, _path: &std::ffi::OsStr) -> Result<String, &'static str> {
    #[cfg(not(windows))]
    let current = exe.canonicalize().map_err(|_| "EXECUTABLE_UNAVAILABLE")?;
    #[cfg(windows)]
    let current = {
        if !exe.is_absolute() || !exe.is_file() {
            return Err("EXECUTABLE_UNAVAILABLE");
        }
        exe.to_path_buf()
    };
    let text = current.to_str().ok_or("EXECUTABLE_UNAVAILABLE")?;
    if text.contains(['\n', '\r', '\0']) {
        return Err("EXECUTABLE_UNAVAILABLE");
    }
    Ok(text.to_owned())
}

fn shell_command_for(executable: &str, windows: bool) -> Result<String, &'static str> {
    if executable.is_empty() || executable.contains(['\n', '\r', '\0']) {
        return Err("EXECUTABLE_UNAVAILABLE");
    }
    let marker = STANDARD.encode(executable.as_bytes());
    if windows {
        let quoted = executable.replace('\'', "''");
        let script = format!("# xyz-axi-managed:{marker}\n& '{quoted}' {AMBIENT_FLAG}");
        let bytes: Vec<u8> = script.encode_utf16().flat_map(u16::to_le_bytes).collect();
        Ok(format!(
            "powershell.exe -NoProfile -NonInteractive -EncodedCommand {}",
            STANDARD.encode(bytes)
        ))
    } else {
        let quoted = format!("'{}'", executable.replace('\'', "'\\''"));
        Ok(format!(
            "if [ \"$(command -v xyz-axi)\" -ef {quoted} ]; then xyz-axi {AMBIENT_FLAG}; else {quoted} {AMBIENT_FLAG}; fi # xyz-axi-managed:{marker}"
        ))
    }
}

pub fn shell_command(executable: &str) -> Result<String, &'static str> {
    shell_command_for(executable, cfg!(windows))
}

pub fn plugin(executable: &str) -> Result<String, &'static str> {
    let encoded = serde_json::to_string(executable).map_err(|_| "INVALID_CONFIG")?;
    Ok(include_str!("hook_plugin.js").replace("__XYZ_AXI_EXECUTABLE__", &encoded))
}

pub fn config_paths(
    home: &Path,
    project: &Path,
    project_scope: bool,
    claude_home: Option<&Path>,
    codex_home: Option<&Path>,
    opencode_home: Option<&Path>,
    xdg_config_home: Option<&Path>,
) -> [PathBuf; 4] {
    let claude = claude_home
        .map(Path::to_path_buf)
        .unwrap_or_else(|| home.join(".claude"));
    let codex = codex_home
        .map(Path::to_path_buf)
        .unwrap_or_else(|| home.join(".codex"));
    let plugin = if project_scope {
        project.join(".opencode/plugins")
    } else {
        opencode_home
            .map(Path::to_path_buf)
            .unwrap_or_else(|| {
                xdg_config_home
                    .map(Path::to_path_buf)
                    .unwrap_or_else(|| home.join(".config"))
                    .join("opencode")
            })
            .join("plugins")
    };
    [
        if project_scope {
            project.join(".claude/settings.json")
        } else {
            claude.join("settings.json")
        },
        if project_scope {
            project.join(".codex/hooks.json")
        } else {
            codex.join("hooks.json")
        },
        codex.join("config.toml"),
        plugin.join("axi-xyz-axi.js"),
    ]
}

#[cfg(test)]
mod launch_tests {
    use super::*;

    #[test]
    fn windows_encoded_command_is_owned_only_when_its_entire_script_matches() {
        let command = shell_command_for(r"C:\Program Files\xyz-axi\xyz-axi.exe", true).unwrap();
        let hook = json!({"type":"command","command":command});
        assert!(managed_hook(&hook));
        let mut changed = hook.clone();
        changed["command"] = json!(format!("{} extra", command));
        assert!(!managed_hook(&changed));
        assert!(!managed_hook(
            &json!({"type":"command","command":"wrapper --xyz-axi-ambient-context --xyz-axi-managed-hook"})
        ));
    }
}
