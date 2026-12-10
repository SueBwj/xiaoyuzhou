use std::{
    ffi::{OsStr, OsString, c_void},
    fs::{File, OpenOptions},
    io::{self, Read},
    os::windows::{
        ffi::{OsStrExt, OsStringExt},
        fs::OpenOptionsExt,
        io::{AsRawHandle, FromRawHandle, OwnedHandle},
    },
    path::{Component, Path, PathBuf, Prefix},
    ptr::null_mut,
};
use windows_sys::Win32::{
    Foundation::{
        ERROR_FILE_NOT_FOUND, ERROR_NO_TOKEN, GENERIC_EXECUTE, GENERIC_READ, GENERIC_WRITE,
        INVALID_HANDLE_VALUE, LocalFree,
    },
    Security::{
        ACE_HEADER, ACL_REVISION, ACL_REVISION_DS,
        Authorization::{
            ConvertSidToStringSidW, ConvertStringSecurityDescriptorToSecurityDescriptorW,
            GetSecurityInfo, SE_FILE_OBJECT,
        },
        DACL_SECURITY_INFORMATION, EqualSid, GetAce, GetTokenInformation, INHERIT_ONLY_ACE,
        IsValidAcl, IsValidSid, IsWellKnownSid, OWNER_SECURITY_INFORMATION, PSID,
        SECURITY_ATTRIBUTES, TOKEN_QUERY, TOKEN_USER, TokenUser, WinBuiltinAdministratorsSid,
        WinLocalSystemSid,
    },
    Storage::FileSystem::{
        BY_HANDLE_FILE_INFORMATION, CreateFileW, FILE_ADD_FILE, FILE_ADD_SUBDIRECTORY,
        FILE_ATTRIBUTE_DIRECTORY, FILE_ATTRIBUTE_REPARSE_POINT, FILE_FLAG_BACKUP_SEMANTICS,
        FILE_FLAG_OPEN_REPARSE_POINT, FILE_GENERIC_EXECUTE, FILE_GENERIC_READ, FILE_LIST_DIRECTORY,
        FILE_READ_ATTRIBUTES, FILE_SHARE_READ, FILE_SHARE_WRITE, FILE_TYPE_DISK, GetDriveTypeW,
        GetFileInformationByHandle, GetFileType, GetFinalPathNameByHandleW,
        GetVolumeInformationByHandleW, OPEN_ALWAYS, READ_CONTROL, VOLUME_NAME_GUID,
    },
    System::{
        SystemServices::{
            ACCESS_ALLOWED_ACE_TYPE, ACCESS_DENIED_ACE_TYPE, FILE_PERSISTENT_ACLS,
            SECURITY_DESCRIPTOR_REVISION,
        },
        Threading::{GetCurrentProcess, GetCurrentThread, OpenProcessToken, OpenThreadToken},
        WindowsProgramming::DRIVE_FIXED,
    },
};

fn rejected(reason: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::PermissionDenied, reason)
}

fn wide(value: &OsStr) -> Vec<u16> {
    value.encode_wide().chain([0]).collect()
}

struct LocalAllocation(*mut c_void);
impl Drop for LocalAllocation {
    fn drop(&mut self) {
        unsafe { LocalFree(self.0) };
    }
}

// TOKEN_USER contains a SID pointer into the same allocation.
struct User(Vec<usize>);
impl User {
    fn current() -> io::Result<Self> {
        let mut handle = null_mut();
        if unsafe { OpenThreadToken(GetCurrentThread(), TOKEN_QUERY, 1, &mut handle) } != 0 {
            drop(unsafe { OwnedHandle::from_raw_handle(handle) });
            return Err(rejected("impersonation is unsupported"));
        }
        let error = io::Error::last_os_error();
        if error.raw_os_error() != Some(ERROR_NO_TOKEN as i32) {
            return Err(error);
        }
        if unsafe { OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut handle) } == 0 {
            return Err(io::Error::last_os_error());
        }
        let token = unsafe { OwnedHandle::from_raw_handle(handle) };
        let mut storage = vec![0usize; 256];
        let mut used = 0;
        if unsafe {
            GetTokenInformation(
                token.as_raw_handle(),
                TokenUser,
                storage.as_mut_ptr().cast(),
                (storage.len() * size_of::<usize>()) as u32,
                &mut used,
            )
        } == 0
        {
            return Err(io::Error::last_os_error());
        }
        let user = Self(storage);
        if (used as usize) < size_of::<TOKEN_USER>()
            || user.sid().is_null()
            || unsafe { IsValidSid(user.sid()) } == 0
        {
            return Err(rejected("invalid process owner SID"));
        }
        Ok(user)
    }

    fn sid(&self) -> PSID {
        unsafe { (*self.0.as_ptr().cast::<TOKEN_USER>()).User.Sid }
    }

    fn sid_string(&self) -> io::Result<String> {
        let mut sid = null_mut();
        if unsafe { ConvertSidToStringSidW(self.sid(), &mut sid) } == 0 {
            return Err(io::Error::last_os_error());
        }
        let _local = LocalAllocation(sid.cast());
        // A SID has at most fifteen 32-bit subauthorities in addition to its prefix.
        for len in 0..192 {
            if unsafe { *sid.add(len) } == 0 {
                return String::from_utf16(unsafe { std::slice::from_raw_parts(sid, len) })
                    .map_err(|_| rejected("invalid owner SID encoding"));
            }
        }
        Err(rejected("invalid owner SID length"))
    }
}

fn privileged(sid: PSID) -> bool {
    unsafe {
        IsWellKnownSid(sid, WinLocalSystemSid) != 0
            || IsWellKnownSid(sid, WinBuiltinAdministratorsSid) != 0
    }
}

#[derive(Clone, Copy)]
enum Entry {
    Ancestor,
    Registry,
    File,
}

fn check_security(file: &File, user: PSID, entry: Entry) -> io::Result<()> {
    let mut owner = null_mut();
    let mut dacl = null_mut();
    let mut descriptor = null_mut();
    let status = unsafe {
        GetSecurityInfo(
            file.as_raw_handle(),
            SE_FILE_OBJECT,
            OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION,
            &mut owner,
            null_mut(),
            &mut dacl,
            null_mut(),
            &mut descriptor,
        )
    };
    let _descriptor = LocalAllocation(descriptor);
    if status != 0 {
        return Err(io::Error::from_raw_os_error(status as i32));
    }
    if descriptor.is_null()
        || owner.is_null()
        || unsafe { IsValidSid(owner) } == 0
        || unsafe { EqualSid(owner, user) } == 0
            && !(matches!(entry, Entry::Ancestor) && privileged(owner))
    {
        return Err(rejected("untrusted owner"));
    }
    if dacl.is_null() || unsafe { IsValidAcl(dacl) } == 0 {
        return Err(rejected("missing or invalid DACL"));
    }
    let acl = unsafe { &*dacl };
    if ![ACL_REVISION, ACL_REVISION_DS].contains(&u32::from(acl.AclRevision)) {
        return Err(rejected("unsupported DACL revision"));
    }

    // Add-child rights on an ancestor do not change an existing child. Delete-child,
    // ACL changes, and attribute writes are not safe there or on the registry itself.
    let mut untrusted_allowed =
        FILE_GENERIC_READ | FILE_GENERIC_EXECUTE | GENERIC_READ | GENERIC_EXECUTE;
    if matches!(entry, Entry::Ancestor) {
        untrusted_allowed |= FILE_ADD_FILE | FILE_ADD_SUBDIRECTORY;
    }
    for index in 0..u32::from(acl.AceCount) {
        let mut ace = null_mut();
        if unsafe { GetAce(dacl, index, &mut ace) } == 0 || ace.is_null() {
            return Err(rejected("unreadable ACE"));
        }
        let header = unsafe { &*ace.cast::<ACE_HEADER>() };
        if header.AceFlags & (INHERIT_ONLY_ACE as u8) != 0 {
            continue;
        }
        let kind = u32::from(header.AceType);
        if kind != ACCESS_ALLOWED_ACE_TYPE && kind != ACCESS_DENIED_ACE_TYPE {
            return Err(rejected("unsupported ACE"));
        }
        // Basic allow/deny ACE: a four-byte header and mask, then the complete SID.
        let size = usize::from(header.AceSize);
        if size < 16 {
            return Err(rejected("truncated ACE"));
        }
        let sid = unsafe { ace.byte_add(8) };
        let subauthorities = usize::from(unsafe { *sid.cast::<u8>().add(1) });
        if size != 16 + 4 * subauthorities || unsafe { IsValidSid(sid) } == 0 {
            return Err(rejected("invalid ACE SID"));
        }
        let mask = unsafe { ace.cast::<u32>().add(1).read_unaligned() };
        // Do not infer safety from deny ordering or group membership: every applicable
        // grant must independently stay within the allowed rights for its SID.
        if kind == ACCESS_ALLOWED_ACE_TYPE
            && mask & !untrusted_allowed != 0
            && unsafe { EqualSid(sid, user) } == 0
            && !privileged(sid)
        {
            return Err(rejected("untrusted write grant"));
        }
    }
    Ok(())
}

fn check_entry(file: &File, user: PSID, entry: Entry) -> io::Result<()> {
    let mut info = BY_HANDLE_FILE_INFORMATION::default();
    let handle = file.as_raw_handle();
    if unsafe { GetFileType(handle) } != FILE_TYPE_DISK
        || unsafe { GetFileInformationByHandle(handle, &mut info) } == 0
    {
        return Err(rejected("not a verifiable disk entry"));
    }
    if info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT != 0 {
        return Err(rejected("reparse point"));
    }
    let directory = info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY != 0;
    if directory == matches!(entry, Entry::File) || (!directory && info.nNumberOfLinks != 1) {
        return Err(rejected("unexpected disk entry type or link count"));
    }
    check_security(file, user, entry)
}

fn component_is_plain(name: &OsStr) -> bool {
    const RESERVED: &str = "\"*/:<>?\\|";
    let mut last = None;
    for unit in name.encode_wide() {
        if unit < 32 || RESERVED.encode_utf16().any(|reserved| unit == reserved) {
            return false;
        }
        last = Some(unit);
    }
    last.is_some_and(|unit| unit != u16::from(b' ') && unit != u16::from(b'.'))
}

fn open_directory(path: &Path) -> io::Result<File> {
    OpenOptions::new()
        .access_mode(FILE_LIST_DIRECTORY | FILE_READ_ATTRIBUTES | READ_CONTROL)
        .share_mode(FILE_SHARE_READ)
        .custom_flags(FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT)
        .open(path)
}

fn fixed_volume_root(drive: &File) -> io::Result<PathBuf> {
    let mut flags = 0;
    let mut fs_name = [0; 16];
    if unsafe {
        GetVolumeInformationByHandleW(
            drive.as_raw_handle(),
            null_mut(),
            0,
            null_mut(),
            null_mut(),
            &mut flags,
            fs_name.as_mut_ptr(),
            fs_name.len() as u32,
        )
    } == 0
        || flags & FILE_PERSISTENT_ACLS == 0
        || !fs_name[..5].iter().copied().eq("NTFS\0".encode_utf16())
    {
        return Err(rejected("unsupported filesystem"));
    }
    let mut name = [0; 64];
    let len = unsafe {
        GetFinalPathNameByHandleW(
            drive.as_raw_handle(),
            name.as_mut_ptr(),
            name.len() as u32,
            VOLUME_NAME_GUID,
        )
    } as usize;
    // A drive alias can name a subdirectory. Only accept an actual volume root and
    // use its volume GUID, not the caller's drive mapping, for all subsequent opens.
    if len != 49
        || !name[..11].iter().copied().eq(r"\\?\Volume{".encode_utf16())
        || !name[..len].ends_with(&[u16::from(b'}'), u16::from(b'\\')])
    {
        return Err(rejected("drive is not a local volume root"));
    }
    Ok(PathBuf::from(OsString::from_wide(&name[..len])))
}

pub(super) struct RegistryLock<'a> {
    _file: File,
    _registry: &'a Registry,
}

pub(super) struct Registry {
    path: PathBuf,
    user: User,
    _directories: Vec<File>,
}

impl Registry {
    pub(super) fn open(path: &Path) -> io::Result<Self> {
        let mut components = path.components();
        let drive = match components.next() {
            Some(Component::Prefix(p)) => match p.kind() {
                Prefix::Disk(drive) | Prefix::VerbatimDisk(drive) => drive,
                _ => return Err(rejected("unsupported registry path prefix")),
            },
            _ => return Err(rejected("registry must use an absolute local drive path")),
        };
        if components.next() != Some(Component::RootDir) {
            return Err(rejected("registry must use an absolute local drive path"));
        }
        let mut names = components
            .map(|part| match part {
                Component::Normal(name) if component_is_plain(name) => Ok(name),
                _ => Err(rejected("unsupported registry path component")),
            })
            .collect::<io::Result<Vec<_>>>()?
            .into_iter()
            .peekable();
        if names.peek().is_none() {
            return Err(rejected("volume root is not a registry"));
        }
        let user = User::current()?;
        let drive_path = format!(r"{}:\", char::from(drive));
        if unsafe { GetDriveTypeW(wide(OsStr::new(&drive_path)).as_ptr()) } != DRIVE_FIXED {
            return Err(rejected("unsupported drive"));
        }
        let root = open_directory(Path::new(&drive_path))?;
        check_entry(&root, user.sid(), Entry::Ancestor)?;
        let mut path = fixed_volume_root(&root)?;
        let mut directories = vec![root];
        while let Some(name) = names.next() {
            path.push(name);
            let directory = open_directory(&path)?;
            let entry = if names.peek().is_some() {
                Entry::Ancestor
            } else {
                Entry::Registry
            };
            check_entry(&directory, user.sid(), entry)?;
            directories.push(directory);
        }
        Ok(Self {
            path,
            user,
            _directories: directories,
        })
    }

    pub(super) fn read_record(&self, name: &OsStr) -> io::Result<Option<Vec<u8>>> {
        if !component_is_plain(name) {
            return Err(rejected("unsupported record name"));
        }
        let file = match OpenOptions::new()
            .read(true)
            .share_mode(FILE_SHARE_READ)
            .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT)
            .open(self.path.join(name))
        {
            Ok(file) => file,
            Err(error) if error.raw_os_error() == Some(ERROR_FILE_NOT_FOUND as i32) => {
                return Ok(None);
            }
            Err(error) => return Err(error),
        };
        check_entry(&file, self.user.sid(), Entry::File)?;
        let mut bytes = Vec::new();
        file.take(4097).read_to_end(&mut bytes)?;
        if bytes.len() > 4096 {
            return Err(rejected("oversized binding record"));
        }
        Ok(Some(bytes))
    }

    pub(super) fn lock(&self) -> io::Result<RegistryLock<'_>> {
        let sid = self.user.sid_string()?;
        let security = descriptor(&format!(
            "O:{sid}D:P(A;;FA;;;{sid})(A;;FA;;;SY)(A;;FA;;;BA)"
        ))?;
        // OPEN_ALWAYS preserves an existing lock and applies this protected DACL only
        // to a new one. Existing and new locks both have to pass the handle check.
        let attributes = SECURITY_ATTRIBUTES {
            nLength: size_of::<SECURITY_ATTRIBUTES>() as u32,
            lpSecurityDescriptor: security.0,
            bInheritHandle: 0,
        };
        let path = self.path.join("binding.lock");
        let handle = unsafe {
            CreateFileW(
                wide(path.as_os_str()).as_ptr(),
                GENERIC_READ | GENERIC_WRITE,
                FILE_SHARE_READ | FILE_SHARE_WRITE,
                &attributes,
                OPEN_ALWAYS,
                FILE_FLAG_OPEN_REPARSE_POINT,
                null_mut(),
            )
        };
        if handle == INVALID_HANDLE_VALUE {
            return Err(io::Error::last_os_error());
        }
        let file = unsafe { File::from_raw_handle(handle) };
        check_entry(&file, self.user.sid(), Entry::File)?;
        file.lock()?;
        Ok(RegistryLock {
            _file: file,
            _registry: self,
        })
    }
}

fn descriptor(sddl: &str) -> io::Result<LocalAllocation> {
    let mut descriptor = null_mut();
    if unsafe {
        ConvertStringSecurityDescriptorToSecurityDescriptorW(
            wide(OsStr::new(sddl)).as_ptr(),
            SECURITY_DESCRIPTOR_REVISION,
            &mut descriptor,
            null_mut(),
        )
    } == 0
        || descriptor.is_null()
    {
        return Err(io::Error::last_os_error());
    }
    Ok(LocalAllocation(descriptor))
}

#[cfg(test)]
#[path = "windows_binding_store_tests.rs"]
mod tests;
