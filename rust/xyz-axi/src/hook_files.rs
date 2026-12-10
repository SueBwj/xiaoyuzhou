use crate::hooks::{self, Action};
use serde_json::{Value, json};
use std::{fs, io::Write, path::Path};

const MARKER: &str = "// xyz-axi managed ambient plugin\n";
const MAX_CONFIG: u64 = 1024 * 1024;

fn read(path: &Path) -> Result<Option<String>, &'static str> {
    let meta = match fs::symlink_metadata(path) {
        Ok(meta) => meta,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(_) => return Err("CONFIG_READ_FAILED"),
    };
    if !meta.file_type().is_file() || meta.len() > MAX_CONFIG {
        return Err("INVALID_CONFIG");
    }
    fs::read_to_string(path)
        .map(Some)
        .map_err(|_| "CONFIG_READ_FAILED")
}

fn replace(path: &Path, content: &str) -> Result<(), &'static str> {
    let parent = path.parent().ok_or("CONFIG_WRITE_FAILED")?;
    fs::create_dir_all(parent).map_err(|_| "CONFIG_WRITE_FAILED")?;
    let temp = parent.join(format!(".xyz-axi-{}.tmp", uuid::Uuid::new_v4()));
    let result = (|| {
        let mut options = fs::OpenOptions::new();
        options.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        let mut file = options.open(&temp).map_err(|_| "CONFIG_WRITE_FAILED")?;
        if let Ok(metadata) = fs::metadata(path) {
            fs::set_permissions(&temp, metadata.permissions())
                .map_err(|_| "CONFIG_WRITE_FAILED")?;
        }
        file.write_all(content.as_bytes())
            .map_err(|_| "CONFIG_WRITE_FAILED")?;
        file.sync_all().map_err(|_| "CONFIG_WRITE_FAILED")?;
        drop(file);
        fs::rename(&temp, path).map_err(|_| "CONFIG_WRITE_FAILED")
    })();
    if result.is_err() {
        let _ = fs::remove_file(&temp);
    }
    result
}

pub fn execute(
    action: Action,
    paths: &[std::path::PathBuf; 4],
    executable: &str,
) -> Result<Value, &'static str> {
    let command = hooks::shell_command(executable)?;
    let mut edits: Vec<(std::path::PathBuf, Option<String>)> = Vec::new();
    let mut states = Vec::new();
    let mut drift = Vec::new();
    for path in &paths[..2] {
        let original = read(path)?;
        let value: Value = match &original {
            Some(text) => serde_json::from_str(text).map_err(|_| "INVALID_CONFIG")?,
            None => json!({}),
        };
        let (_, installed) = hooks::edit_json(&value, Action::Status, &command)?;
        states.push(installed);
        let (_, would_change) = hooks::edit_json(&value, Action::Install, &command)?;
        drift.push(installed && would_change);
        if !matches!(action, Action::Status) {
            let (updated, changed) = hooks::edit_json(&value, action, &command)?;
            if changed {
                let content = format!(
                    "{}\n",
                    serde_json::to_string_pretty(&updated).map_err(|_| "INVALID_CONFIG")?
                );
                edits.push((path.clone(), Some(content)));
            }
        }
    }
    let config = read(&paths[2])?;
    let (toml, needs_feature) = hooks::edit_codex_config(config.as_deref().unwrap_or(""))?;
    if matches!(action, Action::Install) && needs_feature {
        edits.push((paths[2].clone(), Some(toml)));
    }
    let existing = read(&paths[3])?;
    let desired = hooks::plugin(executable)?;
    if existing
        .as_ref()
        .is_some_and(|value| !value.starts_with(MARKER))
    {
        return Err("UNMANAGED_PLUGIN");
    }
    states.push(existing.is_some());
    drift.push(existing.as_ref().is_some_and(|value| value != &desired));
    match action {
        Action::Install if existing.as_deref() != Some(&desired) => {
            edits.push((paths[3].clone(), Some(desired)))
        }
        Action::Uninstall if existing.is_some() => edits.push((paths[3].clone(), None)),
        _ => {}
    }
    let changed = !edits.is_empty();
    for (path, content) in edits {
        match content {
            Some(text) => replace(&path, &text)?,
            None => fs::remove_file(&path).map_err(|_| "CONFIG_WRITE_FAILED")?,
        }
    }
    let actual = match action {
        Action::Install => [true, true, true],
        Action::Uninstall => [false, false, false],
        Action::Status => [states[0], states[1], states[2]],
    };
    let drifted = matches!(action, Action::Status) && drift.iter().any(|v| *v);
    Ok(
        json!({"claude_installed":actual[0],"codex_installed":actual[1],"codex_feature_enabled":matches!(action, Action::Install) || !needs_feature,"opencode_installed":actual[2],"path_drift":drifted,"changed":changed}),
    )
}
