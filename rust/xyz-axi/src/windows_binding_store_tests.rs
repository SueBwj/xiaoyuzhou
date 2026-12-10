use super::*;
use std::fs;
use windows_sys::Win32::{
    Security::{
        Authorization::SetSecurityInfo, CreateWellKnownSid, GetSecurityDescriptorDacl,
        GetSecurityDescriptorOwner, PROTECTED_DACL_SECURITY_INFORMATION, WinWorldSid,
    },
    Storage::FileSystem::{WRITE_DAC, WRITE_OWNER},
    System::{
        IO::DeviceIoControl, Ioctl::FSCTL_SET_REPARSE_POINT,
        SystemServices::IO_REPARSE_TAG_MOUNT_POINT,
    },
};

struct Scratch {
    root: tempfile::TempDir,
    user: User,
}

impl Scratch {
    fn new() -> Self {
        let scratch = Self {
            root: tempfile::tempdir().unwrap(),
            user: User::current().unwrap(),
        };
        scratch.set_acl(scratch.root.path(), "");
        scratch
    }

    fn set_acl(&self, path: &Path, extra_aces: &str) {
        let sid = self.user.sid_string().unwrap();
        let sddl = format!("O:{sid}D:P(A;OICI;FA;;;{sid})(A;OICI;FA;;;SY){extra_aces}");
        self.set_descriptor(path, &sddl);
    }

    fn set_descriptor(&self, path: &Path, sddl: &str) {
        let file = OpenOptions::new()
            .access_mode(WRITE_DAC | WRITE_OWNER)
            .custom_flags(FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT)
            .open(path)
            .unwrap();
        let security = descriptor(sddl).unwrap();
        let (mut owner, mut dacl) = (null_mut(), null_mut());
        let (mut present, mut defaulted) = (0, 0);
        unsafe {
            assert_ne!(
                GetSecurityDescriptorOwner(security.0, &mut owner, &mut defaulted),
                0
            );
            assert_ne!(
                GetSecurityDescriptorDacl(security.0, &mut present, &mut dacl, &mut defaulted),
                0
            );
            assert_ne!(present, 0);
            assert_eq!(
                SetSecurityInfo(
                    file.as_raw_handle(),
                    SE_FILE_OBJECT,
                    OWNER_SECURITY_INFORMATION
                        | DACL_SECURITY_INFORMATION
                        | PROTECTED_DACL_SECURITY_INFORMATION,
                    owner,
                    null_mut(),
                    dacl,
                    null_mut(),
                ),
                0
            );
        }
    }

    fn directory(&self, name: &str) -> PathBuf {
        let path = self.root.path().join(name);
        fs::create_dir_all(&path).unwrap();
        self.set_acl(&path, "");
        path
    }

    fn record(&self, registry: &Path, name: &str) -> PathBuf {
        let path = registry.join(name);
        fs::write(&path, b"{\"version\":1}\n").unwrap();
        self.set_acl(&path, "");
        path
    }
}

fn expect_rejection<T>(result: io::Result<T>, reason: &str) {
    let error = result.err().expect("the binding store accepted the entry");
    assert_eq!(error.kind(), io::ErrorKind::PermissionDenied, "{error}");
    assert_eq!(error.to_string(), reason);
}

#[test]
fn private_registry_locks_and_reads_on_the_native_filesystem() {
    let scratch = Scratch::new();
    let registry = scratch.directory("private registry");
    scratch.set_acl(&registry, "(A;;GR;;;WD)");
    let name = "binding-0000000000000000.json";
    let store = Registry::open(&registry).unwrap();
    assert_eq!(store.read_record(OsStr::new(name)).unwrap(), None);
    let lock = store.lock().unwrap();
    assert!(registry.join("binding.lock").is_file());
    let contender = OpenOptions::new()
        .read(true)
        .write(true)
        .open(registry.join("binding.lock"))
        .unwrap();
    assert!(matches!(
        contender.try_lock(),
        Err(std::fs::TryLockError::WouldBlock)
    ));
    fs::write(registry.join(name), b"{\"version\":1}\n").unwrap();
    scratch.set_acl(&registry.join(name), "(A;;GR;;;WD)");
    assert_eq!(
        store.read_record(OsStr::new(name)).unwrap().as_deref(),
        Some(b"{\"version\":1}\n".as_slice())
    );
    drop(lock);
    contender.try_lock().unwrap();
    contender.unlock().unwrap();
    drop(contender);
    drop(store.lock().unwrap());
    let renamed = registry.with_file_name("renamed registry");
    assert!(fs::rename(&registry, &renamed).is_err());
    drop(store);
    fs::rename(&registry, &renamed).unwrap();
}

#[test]
fn writing_or_replacing_by_untrusted_principals_is_rejected() {
    let scratch = Scratch::new();
    let parent = scratch.directory("parent");
    let registry = scratch.directory("parent/private");
    let name = "binding-0000000000000000.json";
    let record = scratch.record(&registry, name);
    let lock = scratch.record(&registry, "binding.lock");

    scratch.set_acl(&parent, "(A;;0x40;;;WD)");
    expect_rejection(Registry::open(&registry), "untrusted write grant");
    scratch.set_acl(&parent, "(A;;0x4;;;AU)");
    scratch.set_acl(&registry, "(A;;0x4;;;AU)");
    expect_rejection(Registry::open(&registry), "untrusted write grant");
    scratch.set_acl(&registry, "");

    scratch.set_acl(&record, "(A;;WD;;;AU)");
    scratch.set_acl(&lock, "(A;;GW;;;WD)");
    let store = Registry::open(&registry).unwrap();
    expect_rejection(store.read_record(OsStr::new(name)), "untrusted write grant");
    expect_rejection(store.lock(), "untrusted write grant");
    assert_eq!(fs::read(&lock).unwrap(), b"{\"version\":1}\n");
    drop(store);

    scratch.set_descriptor(
        &lock,
        &format!(
            "O:{}D:NO_ACCESS_CONTROL",
            scratch.user.sid_string().unwrap()
        ),
    );
    let store = Registry::open(&registry).unwrap();
    expect_rejection(store.lock(), "missing or invalid DACL");
}

#[test]
fn the_native_owner_must_match_the_expected_user_for_registry_and_files() {
    let scratch = Scratch::new();
    let registry = scratch.directory("private");
    let path = scratch.record(&registry, "binding.lock");
    let dir = open_directory(&registry).unwrap();
    let lock = File::open(path).unwrap();
    let mut different = [0u32; 17];
    let mut bytes = size_of_val(&different) as u32;
    let sid = different.as_mut_ptr().cast();
    assert_ne!(
        unsafe { CreateWellKnownSid(WinWorldSid, null_mut(), sid, &mut bytes) },
        0
    );
    // Comparing the queried owner to another SID requires no privilege to assign ownership.
    expect_rejection(check_entry(&dir, sid, Entry::Registry), "untrusted owner");
    expect_rejection(check_entry(&lock, sid, Entry::File), "untrusted owner");
}

fn junction(path: &Path, target: &Path) {
    fs::create_dir(path).unwrap();
    let target = target.canonicalize().unwrap();
    let target = target.to_str().unwrap().strip_prefix(r"\\?\").unwrap();
    let substitute = format!(r"\??\{target}").encode_utf16().collect::<Vec<_>>();
    let print = target.encode_utf16().collect::<Vec<_>>();
    let substitute_bytes = u16::try_from(2 * substitute.len()).unwrap();
    let print_bytes = u16::try_from(2 * print.len()).unwrap();
    let mut buffer = Vec::new();
    buffer.extend(IO_REPARSE_TAG_MOUNT_POINT.to_le_bytes());
    for value in [
        8 + substitute_bytes + print_bytes + 4,
        0,
        0,
        substitute_bytes,
        substitute_bytes + 2,
        print_bytes,
    ] {
        buffer.extend(value.to_le_bytes());
    }
    for unit in substitute.into_iter().chain([0]).chain(print).chain([0]) {
        buffer.extend(unit.to_le_bytes());
    }
    let file = OpenOptions::new()
        .write(true)
        .custom_flags(FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT)
        .open(path)
        .unwrap();
    let mut returned = 0;
    let status = unsafe {
        DeviceIoControl(
            file.as_raw_handle(),
            FSCTL_SET_REPARSE_POINT,
            buffer.as_ptr().cast(),
            buffer.len() as u32,
            null_mut(),
            0,
            &mut returned,
            null_mut(),
        )
    };
    assert_ne!(status, 0, "{}", io::Error::last_os_error());
}

#[test]
fn rejects_registry_and_ancestor_junctions_and_multiply_linked_storage() {
    let scratch = Scratch::new();
    let trusted = scratch.directory("ordinary");
    let nested = scratch.directory("ordinary/nested");
    assert!(Registry::open(&nested).is_ok());
    let alias = scratch.root.path().join("junction");
    junction(&alias, &trusted);
    expect_rejection(Registry::open(&alias), "reparse point");
    expect_rejection(Registry::open(&alias.join("nested")), "reparse point");
    fs::remove_dir(&alias).unwrap();

    let target = scratch.record(scratch.root.path(), "ordinary-file");
    let record = "binding-0000000000000000.json";
    fs::hard_link(&target, nested.join(record)).unwrap();
    fs::hard_link(&target, nested.join("binding.lock")).unwrap();
    let store = Registry::open(&nested).unwrap();
    let reason = "unexpected disk entry type or link count";
    expect_rejection(store.read_record(OsStr::new(record)), reason);
    expect_rejection(store.lock(), reason);
    assert_eq!(fs::read(&target).unwrap(), b"{\"version\":1}\n");
}

#[test]
fn unsupported_names_fail_before_the_filesystem_is_consulted() {
    for path in [
        r"\\?\UNC\fixture\share\registry",
        r"C:registry",
        r"C:\a\..\registry",
        r"C:\a\registry:stream",
    ] {
        let error = Registry::open(Path::new(path)).err().unwrap();
        assert_eq!(
            error.kind(),
            io::ErrorKind::PermissionDenied,
            "{path}: {error}"
        );
    }
    let scratch = Scratch::new();
    let registry = scratch.directory("private");
    let store = Registry::open(&registry).unwrap();
    expect_rejection(
        store.read_record(OsStr::new("binding.json:stream")),
        "unsupported record name",
    );
}
