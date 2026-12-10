use std::path::{Path, PathBuf};

#[cfg(not(windows))]
use serde_json::{Value, json};
#[cfg(not(windows))]
use std::{
    fs::{self, File, OpenOptions},
    io::{Read, Write},
};

#[cfg(windows)]
#[path = "windows_binding_store.rs"]
mod windows_store;

// Implementations must verify ownership, permissions and stable identity before enabling a binding.
pub trait Trust {
    fn registry(&self, directory: &Path) -> bool;
    fn project_identity(&self, directory: &Path) -> Option<String>;
    fn executable_identity(&self, executable: &Path) -> Option<String>;
}

pub struct DisabledTrust;
impl Trust for DisabledTrust {
    fn registry(&self, _: &Path) -> bool {
        false
    }
    fn project_identity(&self, _: &Path) -> Option<String> {
        None
    }
    fn executable_identity(&self, _: &Path) -> Option<String> {
        None
    }
}

#[cfg(not(windows))]
fn checked_paths(
    registry: &Path,
    project: &Path,
    executable: &Path,
    trust: &impl Trust,
) -> Result<(PathBuf, PathBuf, PathBuf, String, String), &'static str> {
    let registry = registry.canonicalize().map_err(|_| "UNTRUSTED_BINDING")?;
    let project = project.canonicalize().map_err(|_| "UNTRUSTED_BINDING")?;
    let executable = executable.canonicalize().map_err(|_| "UNTRUSTED_BINDING")?;
    if !registry.is_dir()
        || !project.is_dir()
        || !executable.is_file()
        || registry.starts_with(&project)
        || executable.starts_with(&project)
        || !trust.registry(&registry)
    {
        return Err("UNTRUSTED_BINDING");
    }
    let project_id = trust
        .project_identity(&project)
        .filter(|id| !id.is_empty())
        .ok_or("UNTRUSTED_BINDING")?;
    let executable_id = trust
        .executable_identity(&executable)
        .filter(|id| !id.is_empty())
        .ok_or("UNTRUSTED_BINDING")?;
    Ok((registry, project, executable, project_id, executable_id))
}

#[cfg(not(windows))]
fn open_read(path: &Path) -> std::io::Result<File> {
    let mut options = OpenOptions::new();
    options.read(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC);
    }
    options.open(path)
}

#[cfg(not(windows))]
fn read_record(path: &Path) -> Result<Option<Vec<u8>>, &'static str> {
    let file = match open_read(path) {
        Ok(file) => file,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(_) => return Err("INVALID_BINDING"),
    };
    let meta = file.metadata().map_err(|_| "INVALID_BINDING")?;
    if !meta.is_file() {
        return Err("INVALID_BINDING");
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        if meta.uid() != unsafe { libc::geteuid() } || meta.mode() & 0o077 != 0 || meta.nlink() != 1
        {
            return Err("INVALID_BINDING");
        }
    }
    let mut bytes = Vec::new();
    file.take(4097)
        .read_to_end(&mut bytes)
        .map_err(|_| "INVALID_BINDING")?;
    if bytes.len() > 4096 {
        return Err("INVALID_BINDING");
    }
    Ok(Some(bytes))
}

#[cfg(not(windows))]
fn record_path(registry: &Path, project: &Path) -> PathBuf {
    let mut hash = 0xcbf29ce484222325u64;
    for byte in project.to_string_lossy().as_bytes() {
        hash = (hash ^ u64::from(*byte)).wrapping_mul(0x100000001b3);
    }
    registry.join(format!("binding-{hash:016x}.json"))
}

pub fn register(
    registry: &Path,
    project: &Path,
    executable: &Path,
    trust: &impl Trust,
) -> Result<PathBuf, &'static str> {
    #[cfg(windows)]
    {
        let _ = (registry, project, executable, trust);
        // Storage validation is not a substitute for trusted project and executable identity.
        Err("PLATFORM_TRUST_UNAVAILABLE")
    }
    #[cfg(not(windows))]
    {
        register_local(registry, project, executable, trust)
    }
}

#[cfg(not(windows))]
fn register_local(
    registry: &Path,
    project: &Path,
    executable: &Path,
    trust: &impl Trust,
) -> Result<PathBuf, &'static str> {
    let (registry, project, executable, project_id, executable_id) =
        checked_paths(registry, project, executable, trust)?;
    let project = project.to_str().ok_or("UNTRUSTED_BINDING")?;
    let executable = executable.to_str().ok_or("UNTRUSTED_BINDING")?;
    let data = serde_json::to_vec(&json!({"version":1,"project":project,"executable":executable,"project_identity":project_id,"executable_identity":executable_id})).map_err(|_| "INVALID_BINDING")?;
    if data.len() > 4096 {
        return Err("INVALID_BINDING");
    }
    let path = record_path(&registry, Path::new(project));
    let mut lock_options = OpenOptions::new();
    lock_options.read(true).write(true).create(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        lock_options
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC);
    }
    let lock = lock_options
        .open(registry.join("binding.lock"))
        .map_err(|_| "BINDING_WRITE_FAILED")?;
    let meta = lock.metadata().map_err(|_| "BINDING_WRITE_FAILED")?;
    if !meta.is_file() {
        return Err("BINDING_WRITE_FAILED");
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        if meta.uid() != unsafe { libc::geteuid() } || meta.mode() & 0o077 != 0 || meta.nlink() != 1
        {
            return Err("BINDING_WRITE_FAILED");
        }
    }
    lock.lock().map_err(|_| "BINDING_WRITE_FAILED")?;
    if let Some(existing) = read_record(&path)? {
        if existing == data {
            return Ok(path);
        }
        let old: Value = serde_json::from_slice(&existing).map_err(|_| "INVALID_BINDING")?;
        if old.get("project").and_then(Value::as_str) != Some(project) {
            return Err("BINDING_CONFLICT");
        }
    }
    let temp = registry.join(format!(".binding-{}", uuid::Uuid::new_v4()));
    let mut options = OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC);
    }
    let result = (|| {
        let mut file = options.open(&temp).map_err(|_| "BINDING_WRITE_FAILED")?;
        file.write_all(&data)
            .and_then(|_| file.sync_all())
            .map_err(|_| "BINDING_WRITE_FAILED")?;
        drop(file);
        fs::rename(&temp, &path).map_err(|_| "BINDING_WRITE_FAILED")?;
        Ok(path)
    })();
    if result.is_err() {
        let _ = fs::remove_file(&temp);
    }
    result
}

pub fn resolve(registry: &Path, record: &Path, cwd: &Path, trust: &impl Trust) -> Option<PathBuf> {
    #[cfg(windows)]
    {
        let _ = (registry, record, cwd, trust);
        None
    }
    #[cfg(not(windows))]
    {
        resolve_with_platform(registry, record, cwd, trust, true)
    }
}

#[cfg(not(windows))]
fn resolve_with_platform(
    registry: &Path,
    record: &Path,
    cwd: &Path,
    trust: &impl Trust,
    supported: bool,
) -> Option<PathBuf> {
    if !supported {
        return None;
    }
    let registry = registry.canonicalize().ok()?;
    if !trust.registry(&registry) || record.parent()? != registry {
        return None;
    }
    let value: Value = serde_json::from_slice(&read_record(record).ok()??).ok()?;
    if value.as_object()?.len() != 5 || value.get("version")?.as_u64()? != 1 {
        return None;
    }
    let project = Path::new(value.get("project")?.as_str()?);
    let executable = Path::new(value.get("executable")?.as_str()?);
    let (_, project, executable, project_id, executable_id) =
        checked_paths(&registry, project, executable, trust).ok()?;
    if cwd.canonicalize().ok()? != project
        || record_path(&registry, &project) != record
        || value.get("project_identity")?.as_str()? != project_id
        || value.get("executable_identity")?.as_str()? != executable_id
    {
        return None;
    }
    Some(executable)
}

#[cfg(test)]
#[path = "local_binding_tests.rs"]
mod tests;
