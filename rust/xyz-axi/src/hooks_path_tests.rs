use crate::hooks;

#[cfg(unix)]
#[test]
fn session_path_shadow_cannot_replace_the_installed_executable() {
    use std::os::unix::fs::{PermissionsExt, symlink};
    let dir = tempfile::tempdir().unwrap();
    let first = dir.path().join("first");
    let second = dir.path().join("second space");
    std::fs::create_dir_all(&first).unwrap();
    std::fs::create_dir_all(&second).unwrap();
    let binary = second.join("xyz-axi");
    std::fs::write(&binary, "#!/bin/sh\nprintf 'expected %s\\n' \"$*\"\n").unwrap();
    std::fs::set_permissions(&binary, std::fs::Permissions::from_mode(0o755)).unwrap();
    let other = first.join("xyz-axi");
    std::fs::write(&other, "#!/bin/sh\necho wrong\n").unwrap();
    std::fs::set_permissions(&other, std::fs::Permissions::from_mode(0o755)).unwrap();
    let path = std::env::join_paths([&first, &second]).unwrap();
    let exe = hooks::executable_path(&binary, &path).unwrap();
    let command = hooks::shell_command(&exe).unwrap();
    let run = || {
        std::process::Command::new("/bin/sh")
            .args(["-c", &command])
            .env("PATH", &path)
            .output()
            .unwrap()
    };
    let expected = b"expected --xyz-axi-ambient-context --xyz-axi-managed-hook\n";
    assert_eq!(run().stdout, expected);
    std::fs::remove_file(&other).unwrap();
    symlink(&binary, &other).unwrap();
    assert_eq!(run().stdout, expected);
}

#[cfg(windows)]
#[test]
fn powershell_and_cmd_launch_spaced_fixture_with_changed_path() {
    let root = tempfile::tempdir().unwrap();
    let real = root.path().join("installed ‘files’");
    let shadow = root.path().join("other path");
    std::fs::create_dir_all(&real).unwrap();
    std::fs::create_dir_all(&shadow).unwrap();
    let script = real.join("fixture.cmd");
    std::fs::write(&script, "@echo off\r\necho synthetic home context %*\r\n").unwrap();
    std::fs::write(shadow.join("fixture.cmd"), "@echo off\r\necho wrong\r\n").unwrap();
    std::fs::copy(
        std::env::current_exe().unwrap(),
        shadow.join("powershell.exe"),
    )
    .unwrap();
    let windows = std::path::PathBuf::from(std::env::var_os("SystemRoot").unwrap());
    let system32 = windows.join("System32");
    let powershell = system32.join("WindowsPowerShell/v1.0/powershell.exe");
    let cmd = system32.join("cmd.exe");
    let path = std::env::join_paths([
        shadow.as_path(),
        system32.as_path(),
        powershell.parent().unwrap(),
    ])
    .unwrap();
    let home = root.path().join("home");
    std::fs::create_dir_all(&home).unwrap();
    let paths = hooks::config_paths(&home, root.path(), true, None, None, None, None);
    crate::hook_files::execute(hooks::Action::Install, &paths, script.to_str().unwrap()).unwrap();
    let config: serde_json::Value =
        serde_json::from_str(&std::fs::read_to_string(&paths[0]).unwrap()).unwrap();
    let command = config["hooks"]["SessionStart"][0]["hooks"][0]["command"]
        .as_str()
        .unwrap();
    let bash = std::path::PathBuf::from(std::env::var_os("ProgramFiles").unwrap())
        .join("Git/bin/bash.exe");
    assert!(
        bash.is_file(),
        "Git Bash is required for this host contract test"
    );
    for mut runner in [
        {
            let mut c = std::process::Command::new(&powershell);
            c.args(["-NoProfile", "-NonInteractive", "-Command", command]);
            c
        },
        {
            let mut c = std::process::Command::new(&cmd);
            c.args(["/d", "/s", "/c", command]);
            c
        },
        {
            let mut c = std::process::Command::new(&bash);
            c.args(["-c", command]);
            c
        },
    ] {
        let output = runner
            .env("PATH", &path)
            .current_dir(&shadow)
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        assert_eq!(
            String::from_utf8_lossy(&output.stdout).trim(),
            "synthetic home context --xyz-axi-ambient-context --xyz-axi-managed-hook"
        );
    }
}
