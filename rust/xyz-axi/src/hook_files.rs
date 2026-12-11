use crate::hooks::{self, Action};
use serde_json::{Value, json};
use std::{fs, io::Write, path::Path};

const MARKER: &str = "// xyz-axi managed ambient plugin\n";
const MAX_CONFIG: u64 = 1024 * 1024;

#[derive(Debug)]
pub struct HookFailure {
    pub code: &'static str,
    pub affected: Vec<&'static str>,
}
impl From<&'static str> for HookFailure {
    fn from(code: &'static str) -> Self {
        Self {
            code,
            affected: Vec::new(),
        }
    }
}

struct Edit {
    path: std::path::PathBuf,
    before: Option<String>,
    after: Option<String>,
    host: &'static str,
}

fn apply_edits<F>(edits: &[Edit], mut write: F) -> Result<(), HookFailure>
where
    F: FnMut(&Path, Option<&str>) -> Result<(), &'static str>,
{
    let mut applied: Vec<&Edit> = Vec::new();
    for edit in edits {
        let result = match read(&edit.path) {
            Ok(current) if current == edit.before => write(&edit.path, edit.after.as_deref()),
            Ok(_) => Err("CONFIG_CHANGED"),
            Err(reason) => Err(reason),
        };
        if let Err(reason) = result {
            let mut affected = Vec::new();
            for previous in applied.into_iter().rev() {
                if read(&previous.path).ok().as_ref() != Some(&previous.after)
                    || write(&previous.path, previous.before.as_deref()).is_err()
                {
                    affected.push(previous.host);
                }
            }
            return Err(HookFailure {
                code: if affected.is_empty() {
                    reason
                } else {
                    "ROLLBACK_FAILED"
                },
                affected,
            });
        }
        applied.push(edit);
    }
    Ok(())
}

fn write_value(path: &Path, value: Option<&str>) -> Result<(), &'static str> {
    match value {
        Some(text) => replace(path, text),
        None => fs::remove_file(path).map_err(|_| "CONFIG_WRITE_FAILED"),
    }
}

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
) -> Result<Value, HookFailure> {
    let command = if matches!(action, Action::Uninstall) {
        String::new()
    } else {
        hooks::shell_command(executable)?
    };
    let mut edits: Vec<Edit> = Vec::new();
    let mut states = Vec::new();
    let mut drift = Vec::new();
    for (index, path) in paths[..2].iter().enumerate() {
        let original = read(path)?;
        let value: Value = match &original {
            Some(text) => serde_json::from_str(text).map_err(|_| "INVALID_CONFIG")?,
            None => json!({}),
        };
        let (_, installed) = hooks::edit_json(&value, Action::Status, &command)?;
        states.push(installed);
        let would_change = if matches!(action, Action::Uninstall) {
            false
        } else {
            hooks::edit_json(&value, Action::Install, &command)?.1
        };
        drift.push(installed && would_change);
        if !matches!(action, Action::Status) {
            let (updated, changed) = hooks::edit_json(&value, action, &command)?;
            if changed {
                let content = format!(
                    "{}\n",
                    serde_json::to_string_pretty(&updated).map_err(|_| "INVALID_CONFIG")?
                );
                edits.push(Edit {
                    path: path.clone(),
                    before: original,
                    after: Some(content),
                    host: if index == 0 {
                        "Claude Code"
                    } else {
                        "Codex hooks"
                    },
                });
            }
        }
    }
    let config = read(&paths[2])?;
    let (toml, needs_feature) = hooks::edit_codex_config(config.as_deref().unwrap_or(""))?;
    if matches!(action, Action::Install) && needs_feature {
        edits.push(Edit {
            path: paths[2].clone(),
            before: config,
            after: Some(toml),
            host: "Codex feature",
        });
    }
    let existing = read(&paths[3])?;
    let desired = if matches!(action, Action::Uninstall) {
        String::new()
    } else {
        hooks::plugin(executable)?
    };
    if existing
        .as_ref()
        .is_some_and(|value| !value.starts_with(MARKER))
    {
        return Err("UNMANAGED_PLUGIN".into());
    }
    states.push(existing.is_some());
    drift.push(existing.as_ref().is_some_and(|value| value != &desired));
    match action {
        Action::Install if existing.as_deref() != Some(&desired) => edits.push(Edit {
            path: paths[3].clone(),
            before: existing,
            after: Some(desired),
            host: "OpenCode",
        }),
        Action::Uninstall if existing.is_some() => edits.push(Edit {
            path: paths[3].clone(),
            before: existing,
            after: None,
            host: "OpenCode",
        }),
        _ => {}
    }
    let changed = !edits.is_empty();
    apply_edits(&edits, write_value)?;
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn later_write_failure_restores_earlier_files_and_reports_failed_rollback() {
        let dir = tempfile::tempdir().unwrap();
        let first = dir.path().join("claude.json");
        let second = dir.path().join("codex.json");
        fs::write(&first, "original").unwrap();
        fs::write(&second, "original").unwrap();
        let edits = vec![
            Edit {
                path: first.clone(),
                before: Some("original".into()),
                after: Some("changed".into()),
                host: "Claude Code",
            },
            Edit {
                path: second.clone(),
                before: Some("original".into()),
                after: Some("changed".into()),
                host: "Codex hooks",
            },
        ];
        let mut calls = 0;
        let failure = apply_edits(&edits, |path, value| {
            calls += 1;
            if calls == 2 {
                Err("CONFIG_WRITE_FAILED")
            } else {
                write_value(path, value)
            }
        })
        .unwrap_err();
        assert_eq!(failure.code, "CONFIG_WRITE_FAILED");
        assert!(failure.affected.is_empty());
        assert_eq!(fs::read_to_string(&first).unwrap(), "original");
        let mut calls = 0;
        let failure = apply_edits(&edits, |path, value| {
            calls += 1;
            if calls >= 2 {
                Err("CONFIG_WRITE_FAILED")
            } else {
                write_value(path, value)
            }
        })
        .unwrap_err();
        assert_eq!(failure.code, "ROLLBACK_FAILED");
        assert_eq!(failure.affected, vec!["Claude Code"]);
        assert_eq!(fs::read_to_string(&first).unwrap(), "changed");
    }
}
