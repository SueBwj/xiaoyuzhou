use serde_json::{Value, json};
use std::{
    fs,
    io::Write,
    path::{Path, PathBuf},
};

// Platform implementations must verify ownership, permissions and file identity before enabling a binding.
pub trait Trust {
    fn registry(&self, directory: &Path) -> bool;
    fn project(&self, directory: &Path) -> bool;
    fn executable(&self, executable: &Path) -> bool;
}

pub struct DisabledTrust;
impl Trust for DisabledTrust {
    fn registry(&self, _: &Path) -> bool {
        false
    }
    fn project(&self, _: &Path) -> bool {
        false
    }
    fn executable(&self, _: &Path) -> bool {
        false
    }
}

fn checked_paths(
    registry: &Path,
    project: &Path,
    executable: &Path,
    trust: &impl Trust,
) -> Result<(PathBuf, PathBuf, PathBuf), &'static str> {
    let registry = registry.canonicalize().map_err(|_| "UNTRUSTED_BINDING")?;
    let project = project.canonicalize().map_err(|_| "UNTRUSTED_BINDING")?;
    let executable = executable.canonicalize().map_err(|_| "UNTRUSTED_BINDING")?;
    if !registry.is_dir()
        || !project.is_dir()
        || !executable.is_file()
        || registry.starts_with(&project)
        || executable.starts_with(&project)
        || !trust.registry(&registry)
        || !trust.project(&project)
        || !trust.executable(&executable)
    {
        return Err("UNTRUSTED_BINDING");
    }
    Ok((registry, project, executable))
}

pub fn register(
    registry: &Path,
    project: &Path,
    executable: &Path,
    trust: &impl Trust,
) -> Result<PathBuf, &'static str> {
    let (registry, project, executable) = checked_paths(registry, project, executable, trust)?;
    let project = project.to_str().ok_or("UNTRUSTED_BINDING")?;
    let executable = executable.to_str().ok_or("UNTRUSTED_BINDING")?;
    let data = serde_json::to_vec(&json!({"version":1,"project":project,"executable":executable}))
        .map_err(|_| "INVALID_BINDING")?;
    let path = registry.join(format!("{}.json", uuid::Uuid::new_v4()));
    let mut options = fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    let mut file = options.open(&path).map_err(|_| "BINDING_WRITE_FAILED")?;
    if file.write_all(&data).and_then(|_| file.sync_all()).is_err() {
        let _ = fs::remove_file(&path);
        return Err("BINDING_WRITE_FAILED");
    }
    Ok(path)
}

pub fn resolve(registry: &Path, record: &Path, cwd: &Path, trust: &impl Trust) -> Option<PathBuf> {
    let registry = registry.canonicalize().ok()?;
    if !trust.registry(&registry)
        || record.parent()? != registry
        || !fs::symlink_metadata(record).ok()?.file_type().is_file()
    {
        return None;
    }
    let metadata = fs::metadata(record).ok()?;
    if metadata.len() > 4096 {
        return None;
    }
    let value: Value = serde_json::from_slice(&fs::read(record).ok()?).ok()?;
    if value.as_object()?.len() != 3 || value.get("version")?.as_u64()? != 1 {
        return None;
    }
    let project = Path::new(value.get("project")?.as_str()?);
    let executable = Path::new(value.get("executable")?.as_str()?);
    let (_, project, executable) = checked_paths(&registry, project, executable, trust).ok()?;
    if cwd.canonicalize().ok()? != project {
        return None;
    }
    Some(executable)
}
