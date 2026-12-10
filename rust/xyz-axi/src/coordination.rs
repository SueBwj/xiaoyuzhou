use std::fs::{File, OpenOptions};
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::Path;

pub trait CredentialStore {
    fn load(&self) -> Result<Option<(u64, Vec<u8>)>, ()>;
    fn save(&self, generation: u64, secret: &[u8]) -> Result<(), ()>;
    fn delete(&self) -> Result<bool, ()>;
}

#[derive(Debug, PartialEq, Eq)]
pub enum RefreshError {
    Storage,
    Pending,
    Stale,
    Refresh,
    Existing,
}

fn open_lock(directory: &Path) -> Result<File, RefreshError> {
    let metadata = std::fs::symlink_metadata(directory).map_err(|_| RefreshError::Storage)?;
    if !metadata.is_dir() || metadata.file_type().is_symlink() {
        return Err(RefreshError::Storage);
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
        if metadata.uid() != unsafe { libc::geteuid() } || metadata.mode() & 0o077 != 0 {
            return Err(RefreshError::Storage);
        }
        let mut options = OpenOptions::new();
        options
            .read(true)
            .write(true)
            .create(true)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC);
        let file = options
            .open(directory.join("coordination"))
            .map_err(|_| RefreshError::Storage)?;
        let info = file.metadata().map_err(|_| RefreshError::Storage)?;
        if !info.is_file()
            || info.uid() != unsafe { libc::geteuid() }
            || info.mode() & 0o077 != 0
            || info.nlink() != 1
        {
            return Err(RefreshError::Storage);
        }
        Ok(file)
    }
    #[cfg(windows)]
    {
        use std::os::windows::fs::{MetadataExt, OpenOptionsExt};
        if metadata.file_attributes() & 0x400 != 0 {
            return Err(RefreshError::Storage);
        }
        let mut options = OpenOptions::new();
        options
            .read(true)
            .write(true)
            .create(true)
            .custom_flags(0x00200000);
        let file = options
            .open(directory.join("coordination"))
            .map_err(|_| RefreshError::Storage)?;
        let info = file.metadata().map_err(|_| RefreshError::Storage)?;
        if !info.is_file() || info.file_attributes() & 0x400 != 0 {
            return Err(RefreshError::Storage);
        }
        Ok(file)
    }
}

#[derive(Clone, Copy)]
struct State {
    generation: u64,
    pending: bool,
}

fn read_state(file: &mut File) -> Result<State, RefreshError> {
    file.seek(SeekFrom::Start(0))
        .map_err(|_| RefreshError::Storage)?;
    let mut text = String::new();
    file.take(129)
        .read_to_string(&mut text)
        .map_err(|_| RefreshError::Storage)?;
    if text.len() > 128 {
        return Err(RefreshError::Storage);
    }
    if text.is_empty() {
        return Ok(State {
            generation: 0,
            pending: false,
        });
    }
    let mut fields = text.split_whitespace();
    let generation = fields
        .next()
        .ok_or(RefreshError::Storage)?
        .parse()
        .map_err(|_| RefreshError::Storage)?;
    let pending = match fields.next() {
        Some("0") => false,
        Some("1") => true,
        _ => return Err(RefreshError::Storage),
    };
    if fields.next().is_some() {
        return Err(RefreshError::Storage);
    }
    Ok(State {
        generation,
        pending,
    })
}

fn write_state(file: &mut File, state: State) -> Result<(), RefreshError> {
    file.seek(SeekFrom::Start(0))
        .map_err(|_| RefreshError::Storage)?;
    writeln!(file, "{} {}", state.generation, u8::from(state.pending))
        .map_err(|_| RefreshError::Storage)?;
    let length = file.stream_position().map_err(|_| RefreshError::Storage)?;
    file.set_len(length).map_err(|_| RefreshError::Storage)?;
    file.sync_all().map_err(|_| RefreshError::Storage)
}

fn checked_load<S: CredentialStore>(
    store: &S,
    state: State,
) -> Result<Option<Vec<u8>>, RefreshError> {
    match store.load().map_err(|_| RefreshError::Storage)? {
        Some((generation, value)) if generation == state.generation => Ok(Some(value)),
        Some(_) => Err(RefreshError::Storage),
        None => Ok(None),
    }
}

pub fn load_session<S: CredentialStore>(
    directory: &Path,
    store: &S,
) -> Result<(u64, Option<Vec<u8>>), RefreshError> {
    let mut file = open_lock(directory)?;
    file.lock().map_err(|_| RefreshError::Storage)?;
    let state = read_state(&mut file)?;
    Ok((state.generation, checked_load(store, state)?))
}

pub fn snapshot<S: CredentialStore>(
    directory: &Path,
    store: &S,
) -> Result<(u64, bool), RefreshError> {
    let (generation, session) = load_session(directory, store)?;
    Ok((generation, session.is_some()))
}

pub fn commit<S: CredentialStore>(
    directory: &Path,
    store: &S,
    expected: u64,
    replace: bool,
    secret: &[u8],
) -> Result<(), RefreshError> {
    let mut file = open_lock(directory)?;
    file.lock().map_err(|_| RefreshError::Storage)?;
    let state = read_state(&mut file)?;
    if state.generation != expected {
        return Err(RefreshError::Stale);
    }
    if checked_load(store, state)?.is_some() && !replace {
        return Err(RefreshError::Existing);
    }
    let next = state
        .generation
        .checked_add(1)
        .ok_or(RefreshError::Storage)?;
    write_state(
        &mut file,
        State {
            generation: next,
            pending: false,
        },
    )?;
    store.save(next, secret).map_err(|_| RefreshError::Storage)
}

pub fn logout<S: CredentialStore>(directory: &Path, store: &S) -> Result<bool, RefreshError> {
    let mut file = open_lock(directory)?;
    file.lock().map_err(|_| RefreshError::Storage)?;
    let state = read_state(&mut file)?;
    let next = state
        .generation
        .checked_add(1)
        .ok_or(RefreshError::Storage)?;
    write_state(
        &mut file,
        State {
            generation: next,
            pending: false,
        },
    )?;
    store.delete().map_err(|_| RefreshError::Storage)
}

pub fn refresh_once<S: CredentialStore>(
    directory: &Path,
    store: &S,
    observed_generation: u64,
    refresh: impl FnOnce(&[u8]) -> Result<Vec<u8>, ()>,
) -> Result<(u64, Vec<u8>), RefreshError> {
    let mut file = open_lock(directory)?;
    file.lock().map_err(|_| RefreshError::Storage)?;
    let state = read_state(&mut file)?;
    let current = checked_load(store, state)?.ok_or(RefreshError::Stale)?;
    if state.generation > observed_generation {
        return Ok((state.generation, current));
    }
    if state.generation < observed_generation {
        return Err(RefreshError::Stale);
    }
    if state.pending {
        return Err(RefreshError::Pending);
    }
    let next = state
        .generation
        .checked_add(1)
        .ok_or(RefreshError::Storage)?;
    write_state(
        &mut file,
        State {
            pending: true,
            ..state
        },
    )?;
    let replacement = refresh(&current).map_err(|_| RefreshError::Refresh)?;
    store
        .save(next, &replacement)
        .map_err(|_| RefreshError::Storage)?;
    write_state(
        &mut file,
        State {
            generation: next,
            pending: false,
        },
    )?;
    Ok((next, replacement))
}

pub fn default_directory() -> Result<std::path::PathBuf, RefreshError> {
    #[cfg(target_os = "macos")]
    let base = std::env::var_os("HOME")
        .map(std::path::PathBuf::from)
        .map(|p| p.join("Library/Application Support"));
    #[cfg(target_os = "linux")]
    let base = std::env::var_os("XDG_DATA_HOME")
        .map(std::path::PathBuf::from)
        .or_else(|| {
            std::env::var_os("HOME")
                .map(std::path::PathBuf::from)
                .map(|p| p.join(".local/share"))
        });
    #[cfg(target_os = "windows")]
    let base = std::env::var_os("LOCALAPPDATA").map(std::path::PathBuf::from);
    let base = base
        .filter(|p| p.is_absolute())
        .ok_or(RefreshError::Storage)?;
    let directory = base.join("xyz-axi").join("rust-sessions");
    let mut builder = std::fs::DirBuilder::new();
    builder.recursive(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        builder.mode(0o700);
    }
    builder
        .create(&directory)
        .map_err(|_| RefreshError::Storage)?;
    let metadata = std::fs::symlink_metadata(&directory).map_err(|_| RefreshError::Storage)?;
    if !metadata.is_dir() || metadata.file_type().is_symlink() {
        return Err(RefreshError::Storage);
    }
    Ok(directory)
}
