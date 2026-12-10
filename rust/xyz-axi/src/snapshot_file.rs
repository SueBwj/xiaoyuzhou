use std::io::Read;
use std::path::Path;

const LIMIT: u64 = 10 * 1024 * 1024;

#[cfg(unix)]
pub fn read(path: &Path) -> Result<Vec<u8>, &'static str> {
    use std::ffi::CString;
    use std::os::fd::{AsRawFd, FromRawFd};
    use std::os::unix::ffi::OsStrExt;
    use std::path::Component;

    let mut parts = path.components().peekable();
    let absolute = matches!(parts.peek(), Some(Component::RootDir));
    let mut directory = std::fs::File::open(if absolute { "/" } else { "." })
        .map_err(|_| "Cannot open input file")?;
    if absolute {
        parts.next();
    }
    let components: Vec<_> = parts
        .filter(|part| !matches!(part, Component::CurDir))
        .collect();
    if components.is_empty() {
        return Err("Input must be a regular file");
    }
    for (index, component) in components.iter().enumerate() {
        let name = match component {
            Component::Normal(name) => *name,
            Component::ParentDir => std::ffi::OsStr::new(".."),
            _ => return Err("Cannot open input file"),
        };
        let name = CString::new(name.as_bytes()).map_err(|_| "Cannot open input file")?;
        let last = index + 1 == components.len();
        let flags = libc::O_RDONLY
            | libc::O_CLOEXEC
            | libc::O_NOFOLLOW
            | libc::O_NONBLOCK
            | if last { 0 } else { libc::O_DIRECTORY };
        // Each lookup is relative to an already opened directory and rejects symlinks.
        let fd = unsafe { libc::openat(directory.as_raw_fd(), name.as_ptr(), flags) };
        if fd < 0 {
            return Err("Cannot open input file");
        }
        directory = unsafe { std::fs::File::from_raw_fd(fd) };
    }
    let metadata = directory
        .metadata()
        .map_err(|_| "Cannot inspect input file")?;
    if !metadata.is_file() || metadata.len() > LIMIT {
        return Err("Input must be a regular file no larger than 10 MiB");
    }
    let mut bytes = Vec::new();
    directory
        .take(LIMIT + 1)
        .read_to_end(&mut bytes)
        .map_err(|_| "Cannot read input file")?;
    if bytes.len() as u64 > LIMIT {
        return Err("Input exceeds 10 MiB");
    }
    Ok(bytes)
}

#[cfg(windows)]
pub fn read(_path: &Path) -> Result<Vec<u8>, &'static str> {
    Err("Secure snapshot loading is unavailable on this platform")
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::os::unix::fs::symlink;

    #[test]
    fn approved_snapshot_input_rejects_links_and_oversized_files() {
        let dir = tempfile::tempdir().unwrap();
        let base = std::fs::canonicalize(dir.path()).unwrap();
        let real = base.join("real");
        std::fs::create_dir(&real).unwrap();
        std::fs::write(real.join("history.json"), b"{}").unwrap();
        assert_eq!(read(&real.join("history.json")).unwrap(), b"{}");
        symlink(real.join("history.json"), base.join("file-link")).unwrap();
        symlink(&real, base.join("dir-link")).unwrap();
        assert!(read(&base.join("file-link")).is_err());
        assert!(read(&base.join("dir-link/history.json")).is_err());
        let oversized = std::fs::File::create(real.join("large.json")).unwrap();
        oversized.set_len(LIMIT + 1).unwrap();
        assert!(read(&real.join("large.json")).is_err());
    }
}
