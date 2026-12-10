use crate::hooks;

#[cfg(unix)]
#[test]
fn first_executable_path_must_match_the_current_binary() {
    use std::os::unix::fs::{PermissionsExt, symlink};
    let dir = tempfile::tempdir().unwrap();
    let first = dir.path().join("first");
    let second = dir.path().join("second");
    std::fs::create_dir_all(&first).unwrap();
    std::fs::create_dir_all(&second).unwrap();
    let binary = second.join("xyz-axi");
    std::fs::write(&binary, b"fixture").unwrap();
    std::fs::set_permissions(&binary, std::fs::Permissions::from_mode(0o755)).unwrap();
    let other = first.join("xyz-axi");
    std::fs::write(&other, b"other").unwrap();
    std::fs::set_permissions(&other, std::fs::Permissions::from_mode(0o755)).unwrap();
    let path = std::env::join_paths([&first, &second]).unwrap();
    assert_ne!(hooks::executable_path(&binary, &path).unwrap(), "xyz-axi");
    std::fs::remove_file(&other).unwrap();
    symlink(&binary, &other).unwrap();
    assert_eq!(hooks::executable_path(&binary, &path).unwrap(), "xyz-axi");
}
