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
    let Some(executable) = command.strip_suffix(&format!(" {AMBIENT_FLAG}")) else {
        return false;
    };
    if executable == "xyz-axi" || executable == "xyz-axi.exe" {
        return true;
    }
    let quoted = (executable.starts_with('\'') && executable.ends_with('\''))
        || (executable.starts_with('"') && executable.ends_with('"'));
    if !quoted {
        return false;
    }
    let path = &executable[1..executable.len() - 1];
    if (executable.starts_with('\'') && path.replace("'\\''", "").contains('\''))
        || (executable.starts_with('"') && path.contains('"'))
    {
        return false;
    }
    path.rsplit(['/', '\\'])
        .next()
        .is_some_and(|name| name == "xyz-axi" || name.eq_ignore_ascii_case("xyz-axi.exe"))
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
    let desired = format!("{command} {AMBIENT_FLAG}");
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
        entries.retain(|entry| !managed_hook(entry));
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
    if matches!(action, Action::Install) {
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

fn is_executable(path: &Path) -> bool {
    let Ok(meta) = path.metadata() else {
        return false;
    };
    if !meta.is_file() {
        return false;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        meta.permissions().mode() & 0o111 != 0
    }
    #[cfg(not(unix))]
    {
        true
    }
}

pub fn executable_path(exe: &Path, path: &std::ffi::OsStr) -> Result<String, &'static str> {
    let current = exe.canonicalize().map_err(|_| "EXECUTABLE_UNAVAILABLE")?;
    let name = if cfg!(windows) {
        "xyz-axi.exe"
    } else {
        "xyz-axi"
    };
    for directory in std::env::split_paths(path) {
        let candidate = directory.join(name);
        if is_executable(&candidate) {
            if candidate.canonicalize().ok().as_ref() == Some(&current) {
                return Ok(name.to_owned());
            }
            break;
        }
    }
    let text = current.to_str().ok_or("EXECUTABLE_UNAVAILABLE")?;
    if text.contains(['\n', '\r', '\0']) {
        return Err("EXECUTABLE_UNAVAILABLE");
    }
    Ok(text.to_owned())
}

pub fn shell_command(executable: &str) -> Result<String, &'static str> {
    if executable == "xyz-axi" || executable == "xyz-axi.exe" {
        return Ok(executable.to_owned());
    }
    if cfg!(windows) {
        if executable.contains(['"', '%', '!', '&', '|', '^', '<', '>']) {
            return Err("EXECUTABLE_UNAVAILABLE");
        }
        Ok(format!("\"{executable}\""))
    } else {
        Ok(format!("'{}'", executable.replace('\'', "'\\''")))
    }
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
        home.join(".config/opencode/plugins")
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
