use super::local_binding::{DisabledTrust, Trust, register, resolve};
use std::{
    cell::Cell,
    fs,
    path::{Path, PathBuf},
};

struct FixtureTrust {
    allowed: Cell<bool>,
    registry: PathBuf,
    project: PathBuf,
    executable: PathBuf,
}
impl Trust for FixtureTrust {
    fn registry(&self, path: &Path) -> bool {
        self.allowed.get() && path == self.registry
    }
    fn project(&self, path: &Path) -> bool {
        self.allowed.get() && path == self.project
    }
    fn executable(&self, path: &Path) -> bool {
        self.allowed.get() && path == self.executable
    }
}

#[test]
fn project_binding_requires_explicit_registration_and_current_trust() {
    let temp = tempfile::tempdir().unwrap();
    let registry = temp.path().join("private");
    let project = temp.path().join("checkout");
    let other = temp.path().join("other-checkout");
    let executable = temp.path().join("installed-binary-fixture");
    for path in [&registry, &project, &other] {
        fs::create_dir(path).unwrap();
    }
    fs::write(&executable, "inert fixture").unwrap();
    let trust = FixtureTrust {
        allowed: Cell::new(true),
        registry: registry.canonicalize().unwrap(),
        project: project.canonicalize().unwrap(),
        executable: executable.canonicalize().unwrap(),
    };
    assert!(register(&project, &project, &executable, &trust).is_err());
    assert!(register(&registry, &project, &executable, &DisabledTrust).is_err());
    let record = register(&registry, &project, &executable, &trust).unwrap();
    assert!(fs::read_dir(&project).unwrap().next().is_none());
    assert_eq!(
        resolve(&registry, &record, &project, &trust),
        Some(executable.canonicalize().unwrap())
    );
    assert_eq!(resolve(&registry, &record, &other, &trust), None);
    trust.allowed.set(false);
    assert_eq!(resolve(&registry, &record, &project, &trust), None);
    trust.allowed.set(true);
    fs::write(
        &record,
        r#"{"version":1,"project":"invalid","executable":"invalid","extra":true}"#,
    )
    .unwrap();
    assert_eq!(resolve(&registry, &record, &project, &trust), None);
}
