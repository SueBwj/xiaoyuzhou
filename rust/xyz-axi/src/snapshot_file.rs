use std::io::Read;
use std::path::Path;

const LIMIT: u64 = 10 * 1024 * 1024;

#[cfg(test)]
#[test]
fn local_volume_check_binds_open_to_confirmed_device() {
    use std::cell::Cell;
    let calls = Cell::new(0);
    for name in [
        r"\Device\Mup\server\share",
        r"\??\C:\redirect",
        r"\Device\HarddiskVolume2\redirect",
    ] {
        let target: Vec<u16> = name.encode_utf16().collect();
        assert!(with_local_volume(&target, |_| calls.set(calls.get() + 1)).is_err());
    }
    assert_eq!(calls.get(), 0);
    let target: Vec<u16> = r"\Device\HarddiskVolume2".encode_utf16().collect();
    let opened = with_local_volume(&target, |name| {
        calls.set(calls.get() + 1);
        String::from_utf16(name).unwrap()
    })
    .unwrap();
    assert_eq!(opened, r"\Device\HarddiskVolume2");
    assert_eq!(calls.get(), 1);
}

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

#[cfg(any(windows, test))]
fn with_local_volume<T>(target: &[u16], open: impl FnOnce(&[u16]) -> T) -> Result<T, &'static str> {
    let name = String::from_utf16(target).map_err(|_| "Input must be on a local drive")?;
    let Some(number) = name.strip_prefix(r"\Device\HarddiskVolume") else {
        return Err("Input must be on a local drive");
    };
    if number.is_empty() || !number.bytes().all(|b| b.is_ascii_digit()) {
        return Err("Input must be on a local drive");
    }
    Ok(open(target))
}

#[cfg(windows)]
pub fn read(path: &Path) -> Result<Vec<u8>, &'static str> {
    use std::ffi::c_void;
    use std::os::windows::ffi::OsStrExt;
    use std::os::windows::fs::MetadataExt;
    use std::os::windows::io::{AsRawHandle, FromRawHandle};
    use std::path::{Component, Prefix};

    #[repr(C)]
    struct UnicodeString {
        length: u16,
        maximum_length: u16,
        buffer: *mut u16,
    }
    #[repr(C)]
    struct ObjectAttributes {
        length: u32,
        root_directory: *mut c_void,
        object_name: *mut UnicodeString,
        attributes: u32,
        security_descriptor: *mut c_void,
        security_quality_of_service: *mut c_void,
    }
    #[repr(C)]
    struct IoStatusBlock {
        status: usize,
        information: usize,
    }
    #[link(name = "ntdll")]
    unsafe extern "system" {
        fn NtCreateFile(
            handle: *mut *mut c_void,
            access: u32,
            attributes: *mut ObjectAttributes,
            io_status: *mut IoStatusBlock,
            allocation_size: *const i64,
            file_attributes: u32,
            share_access: u32,
            disposition: u32,
            options: u32,
            ea_buffer: *const c_void,
            ea_length: u32,
        ) -> i32;
    }
    #[link(name = "kernel32")]
    unsafe extern "system" {
        fn QueryDosDeviceW(device: *const u16, target: *mut u16, length: u32) -> u32;
    }
    const OPEN_REPARSE_POINT: u32 = 0x00200000;
    const REPARSE_ATTRIBUTE: u32 = 0x400;
    let absolute = if path.is_absolute() {
        path.to_path_buf()
    } else {
        std::env::current_dir()
            .map_err(|_| "Cannot open input file")?
            .join(path)
    };
    let mut parts = absolute.components();
    let prefix = match parts.next() {
        Some(Component::Prefix(p)) => p,
        _ => return Err("Cannot open input file"),
    };
    let drive = match prefix.kind() {
        Prefix::Disk(letter) | Prefix::VerbatimDisk(letter) => letter,
        _ => return Err("Input must be on a local drive"),
    };
    if parts.next() != Some(Component::RootDir) {
        return Err("Cannot open input file");
    }
    let device = [u16::from(drive), b':' as u16, 0];
    let mut targets = vec![0u16; 32768];
    let length =
        unsafe { QueryDosDeviceW(device.as_ptr(), targets.as_mut_ptr(), targets.len() as u32) }
            as usize;
    if length == 0 || length > targets.len() {
        return Err("Input must be on a local drive");
    }
    let end = targets[..length]
        .iter()
        .position(|c| *c == 0)
        .ok_or("Input must be on a local drive")?;
    let mut directory = with_local_volume(&targets[..end], |target| {
        let mut name = target.to_vec();
        name.push(b'\\' as u16);
        let length = u16::try_from(name.len() * 2).map_err(|_| "Cannot open input file")?;
        let mut unicode = UnicodeString {
            length,
            maximum_length: length,
            buffer: name.as_mut_ptr(),
        };
        let mut attributes = ObjectAttributes {
            length: std::mem::size_of::<ObjectAttributes>() as u32,
            root_directory: std::ptr::null_mut(),
            object_name: &mut unicode,
            attributes: 0x40,
            security_descriptor: std::ptr::null_mut(),
            security_quality_of_service: std::ptr::null_mut(),
        };
        let mut io = IoStatusBlock {
            status: 0,
            information: 0,
        };
        let mut handle = std::ptr::null_mut();
        let status = unsafe {
            NtCreateFile(
                &mut handle,
                0x80000000 | 0x00100000,
                &mut attributes,
                &mut io,
                std::ptr::null(),
                0,
                0x7,
                1,
                OPEN_REPARSE_POINT | 0x20 | 0x1,
                std::ptr::null(),
                0,
            )
        };
        if status < 0 || handle.is_null() {
            return Err("Cannot open input file");
        }
        Ok(unsafe { std::fs::File::from_raw_handle(handle.cast()) })
    })??;
    if directory
        .metadata()
        .map_err(|_| "Cannot inspect input file")?
        .file_attributes()
        & REPARSE_ATTRIBUTE
        != 0
    {
        return Err("Cannot open input file");
    }
    let components: Vec<_> = parts.filter(|p| !matches!(p, Component::CurDir)).collect();
    if components.is_empty() {
        return Err("Input must be a regular file");
    }
    for (index, component) in components.iter().enumerate() {
        let name = match component {
            Component::Normal(name) => *name,
            Component::ParentDir => std::ffi::OsStr::new(".."),
            _ => return Err("Cannot open input file"),
        };
        let mut name: Vec<u16> = name.encode_wide().collect();
        let length = name
            .len()
            .checked_mul(2)
            .and_then(|n| u16::try_from(n).ok())
            .ok_or("Cannot open input file")?;
        if length == 0 || name.contains(&0) {
            return Err("Cannot open input file");
        }
        let mut unicode = UnicodeString {
            length,
            maximum_length: length,
            buffer: name.as_mut_ptr(),
        };
        let mut attributes = ObjectAttributes {
            length: std::mem::size_of::<ObjectAttributes>() as u32,
            root_directory: directory.as_raw_handle().cast(),
            object_name: &mut unicode,
            attributes: 0x40,
            security_descriptor: std::ptr::null_mut(),
            security_quality_of_service: std::ptr::null_mut(),
        };
        let mut io = IoStatusBlock {
            status: 0,
            information: 0,
        };
        let mut handle = std::ptr::null_mut();
        let last = index + 1 == components.len();
        // Relative handle lookups prevent a swapped path component from bypassing the reparse check.
        let status = unsafe {
            NtCreateFile(
                &mut handle,
                0x80000000 | 0x00100000,
                &mut attributes,
                &mut io,
                std::ptr::null(),
                0,
                0x7,
                1,
                OPEN_REPARSE_POINT | 0x20 | if last { 0x40 } else { 0x1 },
                std::ptr::null(),
                0,
            )
        };
        if status < 0 || handle.is_null() {
            return Err("Cannot open input file");
        }
        directory = unsafe { std::fs::File::from_raw_handle(handle.cast()) };
        let metadata = directory
            .metadata()
            .map_err(|_| "Cannot inspect input file")?;
        if metadata.file_attributes() & REPARSE_ATTRIBUTE != 0 {
            return Err("Cannot open input file");
        }
        if last && (!metadata.is_file() || metadata.len() > LIMIT) {
            return Err("Input must be a regular file no larger than 10 MiB");
        }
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

#[cfg(all(test, windows))]
mod windows_tests {
    use super::*;
    use std::os::windows::fs::{symlink_dir, symlink_file};

    #[test]
    fn approved_snapshot_rejects_network_and_device_roots_before_opening() {
        for path in [
            r"\\example.invalid\share\history.json",
            r"\\?\UNC\example.invalid\share\history.json",
            r"\\.\PhysicalDrive0",
        ] {
            assert_eq!(read(Path::new(path)), Err("Input must be on a local drive"));
        }
    }

    #[test]
    fn approved_snapshot_input_rejects_reparse_points_and_oversized_files() {
        let dir = tempfile::tempdir().unwrap();
        let real = dir.path().join("real");
        std::fs::create_dir(&real).unwrap();
        let file = real.join("history.json");
        std::fs::write(&file, b"{}").unwrap();
        assert_eq!(read(&file).unwrap(), b"{}");
        let file_link = dir.path().join("file-link");
        let directory_link = dir.path().join("dir-link");
        symlink_file(&file, &file_link).expect("create file reparse point");
        symlink_dir(&real, &directory_link).expect("create directory reparse point");
        assert!(read(&file_link).is_err());
        assert!(read(&directory_link.join("history.json")).is_err());
        let oversized = std::fs::File::create(real.join("large.json")).unwrap();
        oversized.set_len(LIMIT + 1).unwrap();
        assert!(read(&real.join("large.json")).is_err());
    }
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
