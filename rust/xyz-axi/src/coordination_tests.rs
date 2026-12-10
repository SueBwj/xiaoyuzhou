use crate::coordination::{CredentialStore, RefreshError, refresh_once};
use std::sync::Mutex;

struct SyntheticStore(Mutex<(u64, Vec<u8>)>);
impl CredentialStore for SyntheticStore {
    fn load(&self) -> Result<Option<(u64, Vec<u8>)>, ()> {
        Ok(Some(self.0.lock().unwrap().clone()))
    }
    fn save(&self, generation: u64, secret: &[u8]) -> Result<(), ()> {
        *self.0.lock().unwrap() = (generation, secret.to_vec());
        Ok(())
    }
    fn delete(&self) -> Result<bool, ()> {
        Err(())
    }
}

#[test]
fn failed_refresh_keeps_a_durable_claim() {
    let temp = tempfile::tempdir().unwrap();
    let dir = temp.path();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    std::fs::write(dir.join("coordination"), "3 0\n").unwrap();
    #[cfg(unix)]
    std::fs::set_permissions(
        dir.join("coordination"),
        std::os::unix::fs::PermissionsExt::from_mode(0o600),
    )
    .unwrap();
    let store = SyntheticStore(Mutex::new((3, b"synthetic-old".to_vec())));
    assert_eq!(
        refresh_once(dir, &store, 3, |_| Err(())),
        Err(RefreshError::Refresh)
    );
    assert_eq!(
        refresh_once(dir, &store, 3, |_| panic!("must not refresh twice")),
        Err(RefreshError::Pending)
    );
}

#[test]
fn approved_unstarted_refresh_releases_its_claim() {
    use crate::coordination::{RefreshDispatchError, refresh_once_guarded};
    let temp = tempfile::tempdir().unwrap();
    let dir = temp.path();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    std::fs::write(dir.join("coordination"), "3 0\n").unwrap();
    #[cfg(unix)]
    std::fs::set_permissions(
        dir.join("coordination"),
        std::os::unix::fs::PermissionsExt::from_mode(0o600),
    )
    .unwrap();
    let store = SyntheticStore(Mutex::new((3, b"synthetic-old".to_vec())));
    assert_eq!(
        refresh_once_guarded(
            dir,
            &store,
            3,
            || Ok(()),
            |_| Err(RefreshDispatchError::NotSent)
        ),
        Err(RefreshError::Refresh)
    );
    assert_eq!(
        refresh_once(dir, &store, 3, |_| Ok(b"synthetic-new".to_vec()))
            .unwrap()
            .0,
        4
    );
}

struct FileStore(std::path::PathBuf);
impl CredentialStore for FileStore {
    fn load(&self) -> Result<Option<(u64, Vec<u8>)>, ()> {
        let raw = std::fs::read_to_string(self.0.join("synthetic-state")).map_err(|_| ())?;
        let generation = raw.parse().map_err(|_| ())?;
        Ok(Some((generation, b"synthetic-token".to_vec())))
    }
    fn save(&self, generation: u64, _: &[u8]) -> Result<(), ()> {
        std::fs::write(self.0.join("synthetic-state"), generation.to_string()).map_err(|_| ())
    }
    fn delete(&self) -> Result<bool, ()> {
        Err(())
    }
}

#[test]
#[ignore = "invoked only by the cross-process coordination test"]
fn refresh_worker() {
    let path = std::env::var_os("XYZ_AXI_TEST_REFRESH_ROOT").expect("worker root");
    let root = std::path::PathBuf::from(path);
    let store = FileStore(root.clone());
    let result = refresh_once(&root, &store, 5, |_| {
        std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(root.join("refreshed"))
            .map_err(|_| ())?;
        Ok(b"synthetic-new".to_vec())
    });
    assert_eq!(result.unwrap().0, 6);
}

#[test]
fn processes_share_the_refresh_claim() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(root, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    std::fs::write(root.join("synthetic-state"), "5").unwrap();
    std::fs::write(root.join("coordination"), "5 0\n").unwrap();
    #[cfg(unix)]
    std::fs::set_permissions(
        root.join("coordination"),
        std::os::unix::fs::PermissionsExt::from_mode(0o600),
    )
    .unwrap();
    let exe = std::env::current_exe().unwrap();
    let spawn = || {
        std::process::Command::new(&exe)
            .args(["--ignored", "--exact", "coordination_tests::refresh_worker"])
            .env("XYZ_AXI_TEST_REFRESH_ROOT", root)
            .spawn()
            .unwrap()
    };
    let mut first = spawn();
    let mut second = spawn();
    assert!(first.wait().unwrap().success());
    assert!(second.wait().unwrap().success());
    assert_eq!(
        std::fs::read_to_string(root.join("synthetic-state")).unwrap(),
        "6"
    );
    assert!(root.join("refreshed").exists());
}

#[derive(Default)]
struct SessionStore(Mutex<Option<(u64, Vec<u8>)>>);
impl CredentialStore for SessionStore {
    fn load(&self) -> Result<Option<(u64, Vec<u8>)>, ()> {
        Ok(self.0.lock().unwrap().clone())
    }
    fn save(&self, generation: u64, secret: &[u8]) -> Result<(), ()> {
        *self.0.lock().unwrap() = Some((generation, secret.to_vec()));
        Ok(())
    }
    fn delete(&self) -> Result<bool, ()> {
        Ok(self.0.lock().unwrap().take().is_some())
    }
}

#[test]
fn logout_invalidates_an_inflight_login() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(root, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let store = SessionStore::default();
    let (initial, exists) = crate::coordination::snapshot(root, &store).unwrap();
    assert!(!exists);
    crate::coordination::commit(root, &store, initial, false, b"synthetic-session").unwrap();
    let (revision, exists) = crate::coordination::snapshot(root, &store).unwrap();
    assert!(exists);
    assert_eq!(
        crate::coordination::commit(root, &store, revision, false, b"replacement"),
        Err(RefreshError::Existing)
    );
    assert!(crate::coordination::logout(root, &store).unwrap());
    assert_eq!(
        crate::coordination::commit(root, &store, revision, true, b"replacement"),
        Err(RefreshError::Stale)
    );
    assert_eq!(
        crate::coordination::snapshot(root, &store).unwrap(),
        (revision + 1, false)
    );
}

struct SaveFailure<'a>(&'a SessionStore);
impl CredentialStore for SaveFailure<'_> {
    fn load(&self) -> Result<Option<(u64, Vec<u8>)>, ()> {
        self.0.load()
    }
    fn save(&self, _: u64, _: &[u8]) -> Result<(), ()> {
        Err(())
    }
    fn delete(&self) -> Result<bool, ()> {
        self.0.delete()
    }
}

#[test]
fn failed_replacement_preserves_session_and_divergence_requires_logout() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(root, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let store = SessionStore::default();
    crate::coordination::commit(root, &store, 0, false, b"synthetic-original").unwrap();
    assert_eq!(
        crate::coordination::commit(root, &SaveFailure(&store), 1, true, b"synthetic-new"),
        Err(RefreshError::Storage)
    );
    assert_eq!(
        crate::coordination::load_session(root, &store).unwrap(),
        (1, Some(b"synthetic-original".to_vec()))
    );
    store.save(2, b"synthetic-diverged").unwrap();
    assert_eq!(
        crate::coordination::snapshot(root, &store),
        Err(RefreshError::Storage)
    );
    assert!(crate::coordination::logout(root, &store).unwrap());
    assert_eq!(
        crate::coordination::snapshot(root, &store).unwrap(),
        (2, false)
    );
}

struct DeleteFailure<'a>(&'a SessionStore);
impl CredentialStore for DeleteFailure<'_> {
    fn load(&self) -> Result<Option<(u64, Vec<u8>)>, ()> {
        self.0.load()
    }
    fn save(&self, generation: u64, value: &[u8]) -> Result<(), ()> {
        self.0.save(generation, value)
    }
    fn delete(&self) -> Result<bool, ()> {
        Err(())
    }
}

#[test]
fn failed_logout_preserves_existing_session() {
    let temp = tempfile::tempdir().unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(temp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let store = SessionStore::default();
    crate::coordination::commit(temp.path(), &store, 0, false, b"synthetic-original").unwrap();
    assert_eq!(
        crate::coordination::logout(temp.path(), &DeleteFailure(&store)),
        Err(RefreshError::Storage)
    );
    assert_eq!(
        crate::coordination::load_session(temp.path(), &store).unwrap(),
        (1, Some(b"synthetic-original".to_vec()))
    );
}
