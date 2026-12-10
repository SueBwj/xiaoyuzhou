#[cfg(unix)]
use super::DisabledTrust;
#[cfg(not(windows))]
use super::resolve_with_platform;
use super::{Trust, register, resolve};
use std::{
    cell::Cell,
    fs,
    path::{Path, PathBuf},
};

struct FixtureTrust {
    allowed: Cell<bool>,
    registry: PathBuf,
}
impl Trust for FixtureTrust {
    fn registry(&self, path: &Path) -> bool {
        self.allowed.get() && path == self.registry
    }
    fn project_identity(&self, path: &Path) -> Option<String> {
        self.allowed
            .get()
            .then(|| fs::read_to_string(path.join("fixture-identity")).ok())
            .flatten()
    }
    fn executable_identity(&self, path: &Path) -> Option<String> {
        self.allowed
            .get()
            .then(|| fs::read_to_string(path).ok())
            .flatten()
    }
}

#[cfg(unix)]
#[test]
fn project_binding_requires_explicit_registration_and_current_trust() {
    use std::os::unix::fs::MetadataExt;
    let temp = tempfile::tempdir().unwrap();
    let registry = temp.path().join("private");
    let project = temp.path().join("checkout");
    let other = temp.path().join("other-checkout");
    let executable = temp.path().join("installed-binary-fixture");
    for path in [&registry, &project, &other] {
        fs::create_dir(path).unwrap();
    }
    fs::write(project.join("fixture-identity"), "original project").unwrap();
    fs::write(&executable, "original inert executable").unwrap();
    let trust = FixtureTrust {
        allowed: Cell::new(true),
        registry: registry.canonicalize().unwrap(),
    };
    assert!(register(&project, &project, &executable, &trust).is_err());
    assert!(register(&registry, &project, &executable, &DisabledTrust).is_err());
    let record = register(&registry, &project, &executable, &trust).unwrap();
    let before = fs::read(&record).unwrap();
    let original = fs::File::open(&record).unwrap();
    let original_id = original.metadata().unwrap().ino();
    assert_eq!(
        register(&registry, &project, &executable, &trust).unwrap(),
        record
    );
    assert_eq!(fs::read(&record).unwrap(), before);
    assert_eq!(fs::metadata(&record).unwrap().ino(), original_id);
    assert_eq!(fs::read_dir(&project).unwrap().count(), 1);
    assert_eq!(
        resolve(&registry, &record, &project, &trust),
        Some(executable.canonicalize().unwrap())
    );
    assert_eq!(resolve(&registry, &record, &other, &trust), None);
    trust.allowed.set(false);
    assert_eq!(resolve(&registry, &record, &project, &trust), None);
    trust.allowed.set(true);
    fs::write(&executable, "replacement inert executable").unwrap();
    assert_eq!(resolve(&registry, &record, &project, &trust), None);
    fs::write(&executable, "original inert executable").unwrap();
    fs::rename(&project, temp.path().join("old-checkout")).unwrap();
    fs::create_dir(&project).unwrap();
    fs::write(project.join("fixture-identity"), "replacement project").unwrap();
    assert_eq!(resolve(&registry, &record, &project, &trust), None);
    fs::write(&record, vec![b'x'; 4097]).unwrap();
    assert_eq!(resolve(&registry, &record, &project, &trust), None);
}

#[test]
fn unsupported_platform_rejects_before_consulting_trust() {
    struct ObservableTrust(Cell<usize>);
    impl Trust for ObservableTrust {
        fn registry(&self, _: &Path) -> bool {
            self.0.set(self.0.get() + 1);
            true
        }
        fn project_identity(&self, _: &Path) -> Option<String> {
            self.0.set(self.0.get() + 1);
            Some("project".into())
        }
        fn executable_identity(&self, _: &Path) -> Option<String> {
            self.0.set(self.0.get() + 1);
            Some("executable".into())
        }
    }
    let root = tempfile::tempdir().unwrap();
    let trust = ObservableTrust(Cell::new(0));
    let record = root.path().canonicalize().unwrap().join("missing-record");
    #[cfg(not(windows))]
    {
        assert_eq!(
            resolve_with_platform(root.path(), &record, root.path(), &trust, false),
            None
        );
        assert_eq!(trust.0.get(), 0);
    }
    #[cfg(windows)]
    {
        assert!(register(root.path(), root.path(), &record, &trust).is_err());
        assert_eq!(resolve(root.path(), &record, root.path(), &trust), None);
        assert_eq!(trust.0.get(), 0);
    }
}

#[cfg(windows)]
#[test]
fn windows_binding_stays_disabled_without_trusted_project_and_executable_identity() {
    let temp = tempfile::tempdir().unwrap();
    let registry = temp.path().join("private");
    let project = temp.path().join("checkout");
    let executable = temp.path().join("fixture.exe");
    fs::create_dir(&registry).unwrap();
    fs::create_dir(&project).unwrap();
    fs::write(project.join("fixture-identity"), "project").unwrap();
    fs::write(&executable, "inert").unwrap();
    let trust = FixtureTrust {
        allowed: Cell::new(true),
        registry: registry.canonicalize().unwrap(),
    };
    assert_eq!(
        register(&registry, &project, &executable, &trust).unwrap_err(),
        "PLATFORM_TRUST_UNAVAILABLE"
    );
    assert!(fs::read_dir(&registry).unwrap().next().is_none());
    assert_eq!(
        resolve(&registry, &registry.join("binding.json"), &project, &trust),
        None
    );
}

#[cfg(unix)]
#[test]
fn binding_record_symlink_is_never_read_or_replaced() {
    use std::os::unix::fs::{PermissionsExt, symlink};
    let temp = tempfile::tempdir().unwrap();
    let registry = temp.path().join("private");
    let project = temp.path().join("checkout");
    let executable = temp.path().join("fixture");
    fs::create_dir(&registry).unwrap();
    fs::create_dir(&project).unwrap();
    fs::write(project.join("fixture-identity"), "project").unwrap();
    fs::write(&executable, "inert").unwrap();
    let trust = FixtureTrust {
        allowed: Cell::new(true),
        registry: registry.canonicalize().unwrap(),
    };
    let record = register(&registry, &project, &executable, &trust).unwrap();
    let target = temp.path().join("target");
    let valid_record = fs::read(&record).unwrap();
    fs::write(&target, &valid_record).unwrap();
    fs::set_permissions(&target, fs::Permissions::from_mode(0o600)).unwrap();
    fs::remove_file(&record).unwrap();
    symlink(&target, &record).unwrap();
    assert_eq!(resolve(&registry, &record, &project, &trust), None);
    assert!(register(&registry, &project, &executable, &trust).is_err());
    assert_eq!(fs::read(target).unwrap(), valid_record);
}
