mod account;
mod auth;
mod coordination;
#[cfg(test)]
mod coordination_tests;
mod credentials;
#[allow(dead_code)]
mod network;
#[cfg(test)]
mod network_tests;
mod qr_live;
mod qr_protocol;
#[cfg(test)]
mod qr_tests;
#[allow(dead_code)]
mod sanitize;
#[cfg(test)]
mod sanitize_tests;
mod terminal;
mod tokens;
mod toon;
#[cfg(test)]
mod toon_tests;

use std::io::{self, Write};
use std::process::ExitCode;

use serde_json::{Value, json};

#[derive(Clone, Copy)]
enum Format {
    Toon,
    Json,
}

fn render(value: &Value, format: Format) -> String {
    match format {
        Format::Json => format!("{}\n", serde_json::to_string_pretty(value).unwrap()),
        Format::Toon => toon::render(value),
    }
}

fn error(message: String, help: &str, format: Format, code: &str, exit: u8) -> (String, u8) {
    (
        render(
            &json!({"code": code, "error": message, "help": help}),
            format,
        ),
        exit,
    )
}

trait AuthServices {
    fn login(&mut self, replace: bool) -> Result<(), &'static str>;
    fn status(&mut self) -> Result<(bool, bool), &'static str>;
    fn logout(&mut self) -> Result<bool, &'static str>;
}

struct NativeAuth;
impl AuthServices for NativeAuth {
    fn login(&mut self, replace: bool) -> Result<(), &'static str> {
        auth::live_login(replace)
    }
    fn status(&mut self) -> Result<(bool, bool), &'static str> {
        auth::live_status()
    }
    fn logout(&mut self) -> Result<bool, &'static str> {
        auth::live_logout()
    }
}

fn run(args: &[String], terminal: bool, services: &mut impl AuthServices) -> (String, u8) {
    if args.len() == 1 && matches!(args[0].as_str(), "-v" | "-V" | "--version") {
        return (format!("{}\n", env!("CARGO_PKG_VERSION")), 0);
    }

    let mut format = Format::Toon;
    let mut format_seen = false;
    let mut remaining = Vec::new();
    let mut index = 0;
    while index < args.len() {
        if args[index] == "--format" {
            if format_seen {
                return error(
                    "--format may be specified only once".into(),
                    "Use --format toon or --format json",
                    Format::Toon,
                    "VALIDATION_ERROR",
                    2,
                );
            }
            format_seen = true;
            match args.get(index + 1).map(String::as_str) {
                Some("json") => format = Format::Json,
                Some("toon") => format = Format::Toon,
                _ => {
                    return error(
                        "--format requires toon or json".into(),
                        "Use --format toon or --format json",
                        Format::Toon,
                        "VALIDATION_ERROR",
                        2,
                    );
                }
            }
            index += 2;
        } else {
            remaining.push(args[index].as_str());
            index += 1;
        }
    }
    if remaining.len() == 1 && matches!(remaining[0], "-v" | "-V" | "--version") {
        return (format!("{}\n", env!("CARGO_PKG_VERSION")), 0);
    }
    if remaining == ["auth"] {
        return error(
            "Missing authentication subcommand".into(),
            "Valid commands: login, status, logout. Use xyz-axi auth --help",
            format,
            "VALIDATION_ERROR",
            2,
        );
    }
    if remaining.starts_with(&["auth", "login"])
        && remaining.contains(&"--offline")
        && remaining.contains(&"--replace")
    {
        return error(
            "--offline and --replace cannot be combined".into(),
            "Use xyz-axi auth login --offline or xyz-axi auth login --replace",
            format,
            "VALIDATION_ERROR",
            2,
        );
    }
    let value = match remaining.as_slice() {
        [] | ["--help"] | ["-h"] => json!({
            "description": "Xiaoyuzhou command line interface",
            "usage": "xyz-axi auth <login|status|logout> [options]",
            "help": "Use xyz-axi auth --help for authentication commands"
        }),
        ["auth", "--help"] | ["auth", "-h"] => json!({
            "description": "Manage Xiaoyuzhou authentication",
            "usage": "xyz-axi auth login [--offline] [--replace] | status | logout",
            "help": "Use --format toon or --format json"
        }),
        ["auth", "login", "--help"] | ["auth", "login", "-h"] => json!({
            "usage": "xyz-axi auth login [--offline] [--replace] [--format toon|json]",
            "description": "Authenticate with the official app or run a synthetic offline login"
        }),
        ["auth", "status", "--help"] | ["auth", "status", "-h"] => json!({
            "usage": "xyz-axi auth status [--format toon|json]",
            "description": "Check the local session and verify it with the account service"
        }),
        ["auth", "logout", "--help"] | ["auth", "logout", "-h"] => json!({
            "usage": "xyz-axi auth logout [--format toon|json]",
            "description": "Remove local credentials without server-side revocation"
        }),
        ["auth", "login", options @ ..]
            if options
                .iter()
                .all(|option| ["--offline", "--replace"].contains(option))
                && options
                    .iter()
                    .filter(|option| **option == "--offline")
                    .count()
                    <= 1
                && options
                    .iter()
                    .filter(|option| **option == "--replace")
                    .count()
                    <= 1 =>
        {
            if options.contains(&"--offline") {
                match auth::offline_login() {
                    Ok(()) => {
                        json!({"mode": "offline", "scope": "invocation", "status": "session_established"})
                    }
                    Err(_) => {
                        return error(
                            "Offline authentication failed".into(),
                            "Run xyz-axi auth login --offline",
                            format,
                            "AUTH_FAILED",
                            1,
                        );
                    }
                }
            } else if !terminal {
                return error(
                    "Login requires a local interactive terminal".into(),
                    "Run xyz-axi auth login in a terminal",
                    format,
                    "TTY_REQUIRED",
                    1,
                );
            } else {
                match services.login(options.contains(&"--replace")) {
                    Ok(()) => json!({"status": "session_established"}),
                    Err(code) => {
                        let help = match code {
                            "SESSION_EXISTS" => {
                                "Run xyz-axi auth login --replace to replace the existing session"
                            }
                            "CREDENTIAL_UNREADABLE" | "CREDENTIAL_SAVE_FAILED" => {
                                "Check the system credential store; if the session is inconsistent, run xyz-axi auth logout before retrying"
                            }
                            "CHALLENGE_REQUIRED" => {
                                "Complete verification in the official app, then run xyz-axi auth login"
                            }
                            "FORBIDDEN" => {
                                "Check account access in the official app before retrying"
                            }
                            "SESSION_CHANGED" => "Run xyz-axi auth status before retrying login",
                            _ => "Run xyz-axi auth login to try again",
                        };
                        return error(
                            "Authentication could not be completed".into(),
                            help,
                            format,
                            code,
                            1,
                        );
                    }
                }
            }
        }
        ["auth", "status"] => match services.status() {
            Ok((false, _)) => json!({"authenticated": false, "help": "Run xyz-axi auth login"}),
            Ok((true, refreshed)) => json!({"authenticated": true, "refreshed": refreshed}),
            Err(code) => {
                return error(
                    "Authentication status could not be verified".into(),
                    match code {
                        "CHALLENGE_REQUIRED" => {
                            "Complete verification in the official app, then run xyz-axi auth status"
                        }
                        "FORBIDDEN" => "Check account access in the official app before retrying",
                        "CREDENTIAL_UNREADABLE" | "CREDENTIAL_SAVE_FAILED" => {
                            "Check the system credential store; if the session is inconsistent, run xyz-axi auth logout"
                        }
                        _ => "Run xyz-axi auth login --replace to restore the session",
                    },
                    format,
                    code,
                    1,
                );
            }
        },
        ["auth", "logout"] => match services.logout() {
            Ok(removed) => json!({"removed": removed, "revocation": "local_only"}),
            Err(code) => {
                return error(
                    "Local credentials could not be removed".into(),
                    "Run xyz-axi auth logout to try again",
                    format,
                    code,
                    1,
                );
            }
        },
        _ => {
            let is_login = remaining.starts_with(&["auth", "login"]);
            let allowed = if is_login {
                "Valid flags: --offline, --replace, --format, --help. Use xyz-axi auth login --help"
            } else if remaining.first() == Some(&"auth") {
                "Valid flags: --format, --help. Use xyz-axi auth --help"
            } else {
                "Valid flags: --format, --help, --version, -v, -V. Use xyz-axi --help"
            };
            let offending = match remaining.as_slice() {
                ["auth", "login", options @ ..] => {
                    let mut seen = Vec::new();
                    options.iter().copied().find(|option| {
                        if !["--offline", "--replace", "--help", "-h"].contains(option)
                            || seen.contains(option)
                        {
                            true
                        } else {
                            seen.push(*option);
                            false
                        }
                    })
                }
                ["auth", "status" | "logout", extra @ ..] => extra
                    .iter()
                    .copied()
                    .find(|arg| !["--help", "-h"].contains(arg))
                    .or_else(|| extra.first().copied()),
                ["auth", "--help" | "-h", extra @ ..] => extra.first().copied(),
                ["auth", command, ..] => Some(*command),
                ["--help" | "-h" | "--version" | "-v" | "-V", extra @ ..] => extra.first().copied(),
                [command, ..] => Some(*command),
                [] => None,
            }
            .unwrap_or("auth");
            return error(
                if remaining.starts_with(&["auth", "login"])
                    || remaining.starts_with(&["auth", "status"])
                    || remaining.starts_with(&["auth", "logout"])
                {
                    if offending.starts_with('-') {
                        format!(
                            "Unknown or unsupported argument: {}",
                            offending.split('=').next().unwrap_or("--")
                        )
                    } else {
                        "Unexpected argument to authentication command".into()
                    }
                } else {
                    format!(
                        "Unknown or unsupported argument: {}",
                        offending.split('=').next().unwrap_or("--")
                    )
                },
                allowed,
                format,
                "VALIDATION_ERROR",
                2,
            );
        }
    };
    (render(&value, format), 0)
}

fn main() -> ExitCode {
    let args: Result<Vec<String>, _> = std::env::args_os()
        .skip(1)
        .map(|arg| arg.into_string())
        .collect();
    let (output, status) = match args {
        Ok(args) if args.len() == 1 && matches!(args[0].as_str(), "-v" | "-V" | "--version") => {
            run(&args, false, &mut NativeAuth)
        }
        Ok(args) => run(&args, terminal::private_terminal(), &mut NativeAuth),
        Err(_) => error(
            "Arguments must be valid UTF-8".into(),
            "Use xyz-axi --help",
            Format::Toon,
            "VALIDATION_ERROR",
            2,
        ),
    };
    match io::stdout().lock().write_all(output.as_bytes()) {
        Ok(()) => ExitCode::from(status),
        Err(err) if err.kind() == io::ErrorKind::BrokenPipe => ExitCode::SUCCESS,
        Err(_) => ExitCode::FAILURE,
    }
}

#[cfg(test)]
mod cli_tests {
    use super::*;
    struct MemoryAuth {
        active: bool,
    }
    impl AuthServices for MemoryAuth {
        fn login(&mut self, replace: bool) -> Result<(), &'static str> {
            if self.active && !replace {
                return Err("SESSION_EXISTS");
            }
            self.active = true;
            Ok(())
        }
        fn status(&mut self) -> Result<(bool, bool), &'static str> {
            Ok((self.active, false))
        }
        fn logout(&mut self) -> Result<bool, &'static str> {
            Ok(std::mem::replace(&mut self.active, false))
        }
    }
    fn args(parts: &[&str]) -> Vec<String> {
        parts.iter().map(|s| (*s).to_owned()).collect()
    }

    #[test]
    fn replacement_and_logout_are_structured() {
        let mut auth = MemoryAuth { active: true };
        let (rejected, code) = run(
            &args(&["auth", "login", "--format", "json"]),
            true,
            &mut auth,
        );
        assert_eq!(code, 1);
        assert_eq!(
            serde_json::from_str::<Value>(&rejected).unwrap()["code"],
            "SESSION_EXISTS"
        );
        assert!(auth.active);
        let (replaced, code) = run(
            &args(&["auth", "login", "--replace", "--format", "json"]),
            true,
            &mut auth,
        );
        assert_eq!(code, 0);
        assert_eq!(
            serde_json::from_str::<Value>(&replaced).unwrap()["status"],
            "session_established"
        );
        let (output, code) = run(
            &args(&["auth", "logout", "--format", "json"]),
            false,
            &mut auth,
        );
        assert_eq!(code, 0);
        let value: Value = serde_json::from_str(&output).unwrap();
        assert_eq!(value["revocation"], "local_only");
        assert_eq!(value["removed"], true);
        assert!(!auth.active);
    }
}
