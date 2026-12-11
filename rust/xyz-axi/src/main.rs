mod account;
mod account_reads;
#[cfg(test)]
mod account_reads_tests;
mod auth;
mod coordination;
#[cfg(test)]
mod coordination_tests;
mod credentials;
mod cursor;
mod episode;
mod episode_lists;
#[allow(dead_code)]
mod history_reads;
#[allow(dead_code)]
mod history_snapshot;
#[allow(dead_code)]
mod hook_files;
#[cfg(test)]
mod hook_files_tests;
#[allow(dead_code)]
mod hooks;
#[cfg(test)]
mod hooks_path_tests;
#[cfg(test)]
mod hooks_tests;
#[allow(dead_code)]
mod local_binding;
#[allow(dead_code)]
mod network;
#[cfg(test)]
mod network_tests;
#[allow(dead_code)]
mod pagination;
#[cfg(windows)]
mod private_export_windows;
#[allow(dead_code)]
mod progress_reads;
mod qr_live;
mod qr_protocol;
#[cfg(test)]
mod qr_tests;
#[allow(dead_code)]
mod queue_reads;
#[allow(dead_code)]
mod sanitize;
#[cfg(test)]
mod sanitize_tests;
#[allow(dead_code)]
mod session_gate;
mod snapshot_file;
#[allow(dead_code)]
mod stats;
mod terminal;
mod tokens;
mod toon;
#[cfg(test)]
mod toon_tests;
mod transcript;
#[allow(dead_code)]
mod write_cli;
#[cfg(test)]
mod write_cli_tests;
#[allow(dead_code)]
mod writes;
#[cfg(test)]
mod writes_adapter_tests;
#[cfg(test)]
mod writes_tests;
#[cfg(test)]
mod writes_transport_tests;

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

type CliStore = Box<dyn coordination::CredentialStore + Send + Sync>;
type CliTransport = Box<
    dyn Fn(
            network::Operation,
            Option<&str>,
            reqwest::header::HeaderMap,
            Option<Vec<u8>>,
        ) -> Result<network::ApiResponse, &'static str>
        + Send
        + Sync,
>;
type CliClient = account::AccountClient<CliStore, CliTransport>;

fn connect_account_client(
    directory: &std::path::Path,
    store: CliStore,
    send: CliTransport,
) -> Result<CliClient, &'static str> {
    account::AccountClient::new(directory, store, send)
}

trait AuthServices {
    fn open_client(&mut self) -> Result<CliClient, &'static str>;
    fn login(&mut self, replace: bool) -> Result<(), &'static str>;
    fn status(&mut self) -> Result<(bool, bool), &'static str>;
    fn logout(&mut self) -> Result<bool, &'static str>;
}

struct NativeAuth;
impl AuthServices for NativeAuth {
    fn open_client(&mut self) -> Result<CliClient, &'static str> {
        let directory = coordination::default_directory().map_err(|_| "CREDENTIAL_UNREADABLE")?;
        let transport = network::ApiClient::new().map_err(|_| "NETWORK_ERROR")?;
        let send: CliTransport = Box::new(move |op, query, headers, body| {
            transport
                .send(op, query, headers, body)
                .map_err(|_| "NETWORK_ERROR")
        });
        connect_account_client(
            &directory,
            Box::new(credentials::NativeStore) as CliStore,
            send,
        )
    }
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
    if remaining.is_empty() {
        return home(format, services);
    }
    if remaining.contains(&"--xyz-axi-ambient-context")
        || remaining.contains(&"--xyz-axi-managed-hook")
    {
        return if remaining == ["--xyz-axi-ambient-context"]
            || remaining == ["--xyz-axi-ambient-context", "--xyz-axi-managed-hook"]
        {
            (String::new(), 0)
        } else {
            error(
                "Invalid session integration arguments".into(),
                "Run the session integration through its configured host",
                format,
                "VALIDATION_ERROR",
                2,
            )
        };
    }
    if matches!(
        remaining.as_slice(),
        ["queue", "add" | "remove", ..] | ["progress", "set", ..]
    ) {
        let group = remaining[0];
        let command = remaining[1];
        if matches!(remaining.as_slice(), [_, _, "--help" | "-h"]) {
            return (render(&write_cli::help(group, command), format), 0);
        }
        let help = match (group, command) {
            ("queue", "add") => "Use xyz-axi queue add <eid>",
            ("queue", "remove") => "Use xyz-axi queue remove <eid>",
            _ => "Use xyz-axi progress set <eid> --seconds <N>",
        };
        let command = match write_cli::parse(&remaining) {
            Ok(command) => command,
            Err(_) => {
                return error(
                    "Invalid update arguments".into(),
                    help,
                    format,
                    "VALIDATION_ERROR",
                    2,
                );
            }
        };
        let client = match services.open_client() {
            Ok(client) => client,
            Err(code) => {
                return error(
                    "The account client could not be opened".into(),
                    "Run xyz-axi auth status to check the session",
                    format,
                    code,
                    1,
                );
            }
        };
        let mut transport = writes::AccountTransport(
            |operation: network::Operation, query: Option<&str>, body: Option<Vec<u8>>| {
                client.request_write_path(operation, query, body)
            },
        );
        return write_cli::execute(
            command,
            &mut transport,
            format,
            &chrono::Local::now().to_rfc3339(),
        );
    }
    if remaining.starts_with(&["setup", "hooks"]) {
        let args = &remaining[2..];
        if args == ["--help"] || args == ["-h"] {
            return (
                render(
                    &json!({"usage":"xyz-axi setup hooks [status|uninstall] [--scope user|project]", "description":"Inspect or remove existing integrations; installation is not available"}),
                    format,
                ),
                0,
            );
        }
        let (action, scope) = match args {
            [] | ["install"] => (hooks::Action::Install, "user"),
            ["status"] => (hooks::Action::Status, "user"),
            ["uninstall"] => (hooks::Action::Uninstall, "user"),
            ["--scope", scope] | ["install", "--scope", scope]
                if ["user", "project"].contains(scope) =>
            {
                (hooks::Action::Install, *scope)
            }
            ["status", "--scope", scope] if ["user", "project"].contains(scope) => {
                (hooks::Action::Status, *scope)
            }
            ["uninstall", "--scope", scope] if ["user", "project"].contains(scope) => {
                (hooks::Action::Uninstall, *scope)
            }
            _ => {
                let unknown = args
                    .iter()
                    .find(|arg| arg.starts_with('-') && !["--scope", "--help", "-h"].contains(arg));
                let message = unknown.map_or_else(
                    || "Invalid hooks arguments".to_owned(),
                    |arg| format!("Unknown flag: {}", arg.split('=').next().unwrap_or("--")),
                );
                return error(
                    message,
                    "Use xyz-axi setup hooks status or uninstall with --scope user|project; installation is not available",
                    format,
                    "VALIDATION_ERROR",
                    2,
                );
            }
        };
        if matches!(action, hooks::Action::Install) {
            return error(
                "Session integration is not available; no configuration was changed".into(),
                &format!(
                    "Use xyz-axi setup hooks status --scope {scope} or xyz-axi setup hooks uninstall --scope {scope} to inspect or remove existing configuration"
                ),
                format,
                "HOOKS_UNAVAILABLE",
                1,
            );
        }
        let result = (|| {
            let home = std::env::var_os(if cfg!(windows) { "USERPROFILE" } else { "HOME" })
                .ok_or("HOME_UNAVAILABLE")?;
            let project = std::env::current_dir().map_err(|_| "CONFIG_READ_FAILED")?;
            let executable = if matches!(action, hooks::Action::Uninstall) {
                String::new()
            } else {
                let exe = std::env::current_exe().map_err(|_| "EXECUTABLE_UNAVAILABLE")?;
                let path = std::env::var_os("PATH").unwrap_or_default();
                hooks::executable_path(&exe, &path)?
            };
            let claude = std::env::var_os("CLAUDE_CONFIG_DIR")
                .filter(|v| !v.is_empty())
                .map(std::path::PathBuf::from);
            let codex = std::env::var_os("CODEX_HOME")
                .filter(|v| !v.is_empty())
                .map(std::path::PathBuf::from);
            let opencode = std::env::var_os("OPENCODE_CONFIG_DIR")
                .filter(|v| !v.is_empty())
                .map(std::path::PathBuf::from);
            let xdg = std::env::var_os("XDG_CONFIG_HOME")
                .filter(|v| !v.is_empty())
                .map(std::path::PathBuf::from);
            let paths = hooks::config_paths(
                std::path::Path::new(&home),
                &project,
                scope == "project",
                claude.as_deref(),
                codex.as_deref(),
                opencode.as_deref(),
                xdg.as_deref(),
            );
            hook_files::execute(action, &paths, &executable)
        })();
        return match result {
            Ok(mut value) => {
                if matches!(action, hooks::Action::Status) {
                    value["session_context_available"] = json!(false);
                }
                (render(&value, format), 0)
            }
            Err(failure) => (
                render(
                    &json!({"code":failure.code, "error":"Session integration could not be updated", "affected":failure.affected, "help":format!("Inspect the affected client configurations, then use xyz-axi setup hooks status --scope {scope} or uninstall --scope {scope}")}),
                    format,
                ),
                1,
            ),
        };
    }
    if let Some(command @ ("episode" | "transcript")) = remaining.first().copied() {
        let mut client: Option<CliClient> = None;
        let mut send = |op: network::Operation, query: Option<&str>, body: Option<Vec<u8>>| {
            if client.is_none() {
                client = Some(services.open_client()?);
            }
            client
                .as_ref()
                .expect("client initialized")
                .request_json(op, query, body)
        };
        let result = if command == "episode" {
            episode::run(&remaining[1..], &mut send)
        } else {
            transcript::run(&remaining[1..], &mut send, network::fetch_transcript)
        };
        return match result {
            Ok(value) => (render(&value, format), 0),
            Err((code, message, status)) => {
                let help = match (code, remaining.get(1).copied()) {
                    ("VALIDATION_ERROR", Some("view")) if command == "episode" => {
                        "Valid flags: --full, --format, --help. Use xyz-axi episode view <eid> [--full]"
                    }
                    ("VALIDATION_ERROR", Some("comments")) => {
                        "Valid flags: --limit, --cursor, --order, --fields, --format, --help. Use xyz-axi episode comments <eid>"
                    }
                    ("VALIDATION_ERROR", Some("view")) => {
                        "Valid flags: --input, --eid, --from, --to, --full, --format, --help"
                    }
                    ("VALIDATION_ERROR", Some("search")) => {
                        "Valid flags: --input, --eid, --from, --to, --context, --limit, --format, --help"
                    }
                    ("VALIDATION_ERROR", Some("export")) => {
                        "Valid flags: --input, --eid, --from, --to, --output, --file-format, --format, --help"
                    }
                    (
                        "NOT_LOGGED_IN"
                        | "AUTH_EXPIRED"
                        | "REFRESH_FAILED"
                        | "SESSION_CHANGED"
                        | "CHALLENGE_REQUIRED"
                        | "FORBIDDEN"
                        | "CREDENTIAL_UNREADABLE"
                        | "CREDENTIAL_SAVE_FAILED",
                        _,
                    ) => account_error_hint(code),
                    ("LOCAL_IO_ERROR", _) => {
                        "Check the input or output path and its permissions; choose a new output file"
                    }
                    (_, _) if command == "episode" => "Use xyz-axi episode --help",
                    _ => "Use xyz-axi transcript --help",
                };
                error(message, help, format, code, status)
            }
        };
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
    if matches!(
        remaining.as_slice(),
        ["history", "--help" | "-h"] | ["history", "list" | "recent" | "summary", "--help" | "-h"]
    ) {
        let (usage, options) = match remaining.get(1).copied() {
            Some("list") => (
                "xyz-axi history list [--limit N] [--fields LIST] [--cursor TOKEN] | xyz-axi history list --input FILE [--limit N] [--fields LIST]",
                vec![
                    "--input FILE: local 1.0.0 export",
                    "--limit N: 1 to 100, default 20",
                    "--fields LIST: choose output fields",
                    "--cursor TOKEN: continue an account list",
                ],
            ),
            Some("recent") => (
                "xyz-axi history recent [--input FILE] [--fields LIST]",
                vec![
                    "--input FILE: local 1.0.0 export",
                    "--fields LIST: choose output fields",
                ],
            ),
            Some("summary") => (
                "xyz-axi history summary [--max-pages N] | xyz-axi history summary --input FILE",
                vec![
                    "--input FILE: local 1.0.0 export",
                    "--max-pages N: account page budget, default 2",
                ],
            ),
            _ => (
                "xyz-axi history <list|recent|summary>",
                vec!["Use the subcommand help for its options"],
            ),
        };
        let examples = match remaining.get(1).copied() {
            Some("list") => vec![
                "xyz-axi history list",
                "xyz-axi history list --input export.json",
            ],
            Some("recent") => vec![
                "xyz-axi history recent",
                "xyz-axi history recent --input export.json",
            ],
            Some("summary") => vec![
                "xyz-axi history summary",
                "xyz-axi history summary --input export.json",
            ],
            _ => vec![
                "xyz-axi history list",
                "xyz-axi history recent",
                "xyz-axi history summary",
            ],
        };
        return (
            render(
                &json!({"usage":usage,"description":"Read account listening history or a local 1.0.0 snapshot","options":options,"examples":examples}),
                format,
            ),
            0,
        );
    }
    if remaining.first() == Some(&"history") && remaining.contains(&"--input") {
        return local_history(&remaining, format);
    }
    if remaining.first() == Some(&"history")
        && matches!(remaining.get(1), Some(&"list" | &"recent" | &"summary"))
    {
        return account_history(&remaining, format, services);
    }
    if matches!(remaining.first(), Some(&"inbox" | &"recommendations")) {
        return episode_list_command(&remaining, format, services);
    }
    if remaining.first() == Some(&"stats") {
        return account_stats(&remaining, format, services);
    }
    if matches!(remaining.as_slice(), ["queue", "--help" | "-h"]) {
        return (
            render(
                &json!({"usage":"xyz-axi queue <list|add|remove> [options]","description":"Inspect or update the playback queue","examples":["xyz-axi queue list", "xyz-axi queue add --help", "xyz-axi queue remove --help"]}),
                format,
            ),
            0,
        );
    }
    if matches!(remaining.as_slice(), ["progress", "--help" | "-h"]) {
        return (
            render(
                &json!({"usage":"xyz-axi progress set <eid> --seconds <N>","description":"Update playback progress"}),
                format,
            ),
            0,
        );
    }
    if remaining.first() == Some(&"queue") && remaining.get(1) == Some(&"list") {
        return account_queue(&remaining, format, services);
    }
    let value = match remaining.as_slice() {
        [] | ["--help"] | ["-h"] => json!({
            "description": "Xiaoyuzhou command line interface",
            "usage": "xyz-axi <auth|history|stats|queue|progress|inbox|recommendations|episode|transcript> [options]",
            "help": "Use a command's --help for its options"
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

fn account_error_hint(code: &str) -> &'static str {
    match code {
        "NOT_LOGGED_IN" => "Run xyz-axi auth login in a local terminal",
        "AUTH_EXPIRED" | "REFRESH_FAILED" | "SESSION_CHANGED" => {
            "Run xyz-axi auth login --replace to restore the session"
        }
        "CHALLENGE_REQUIRED" => {
            "Complete verification in the official app, then run xyz-axi auth status"
        }
        "FORBIDDEN" => "Check account access in the official app before retrying",
        "CREDENTIAL_UNREADABLE" | "CREDENTIAL_SAVE_FAILED" => {
            "Check the system credential store; if the session is inconsistent, run xyz-axi auth logout"
        }
        _ => "Check the account service and run xyz-axi auth status",
    }
}

fn current_guidance() -> Result<String, &'static str> {
    guidance_from(include_str!("skill_guidance.md"))
}

fn guidance_from(text: &str) -> Result<String, &'static str> {
    fn section<'a>(text: &'a str, start: &str, end: &str) -> Result<&'a str, &'static str> {
        if text.matches(start).count() != 1 || text.matches(end).count() != 1 {
            return Err("LOCAL_IO_ERROR");
        }
        let (_, rest) = text.split_once(start).ok_or("LOCAL_IO_ERROR")?;
        let (body, _) = rest.split_once(end).ok_or("LOCAL_IO_ERROR")?;
        Ok(body.trim())
    }
    let reads = section(
        text,
        "<!-- xyz-axi:reads:start -->",
        "<!-- xyz-axi:reads:end -->",
    )?;
    let safety = section(
        text,
        "<!-- xyz-axi:safety:start -->",
        "<!-- xyz-axi:safety:end -->",
    )?;
    Ok(format!("{reads}\n{safety}\n"))
}

fn home(format: Format, services: &mut impl AuthServices) -> (String, u8) {
    home_with_read_only(format, services, false)
}

fn home_with_read_only(
    format: Format,
    services: &mut impl AuthServices,
    read_only: bool,
) -> (String, u8) {
    let bin = match std::env::current_exe() {
        Ok(path) => {
            let base = std::env::var_os("HOME").or_else(|| std::env::var_os("USERPROFILE"));
            match base.and_then(|base| {
                path.strip_prefix(std::path::Path::new(&base))
                    .ok()
                    .map(|rest| rest.to_owned())
            }) {
                Some(rest) => format!("~{}{}", std::path::MAIN_SEPARATOR, rest.display()),
                None => path.display().to_string(),
            }
        }
        Err(_) => {
            return error(
                "Cannot determine executable path".into(),
                "Run xyz-axi --help",
                format,
                "LOCAL_IO_ERROR",
                1,
            );
        }
    };
    let result = (|| {
        let client = match services.open_client() {
            Ok(client) => client,
            Err("NOT_LOGGED_IN") => {
                return Ok(
                    json!({"bin":bin,"description":"Xiaoyuzhou listening and podcast command line interface", "status":"not_logged_in", "authenticated":false, "help":"Run xyz-axi auth login in a local terminal", "guidance":current_guidance()?}),
                );
            }
            Err(error) => return Err(error),
        };
        let client = if read_only {
            client.for_session_home()
        } else {
            client
        };
        let (stats, queue, history) = std::thread::scope(|scope| {
            let stats = scope.spawn(|| account_reads::stats(&client));
            let queue = scope.spawn(|| account_reads::queue(&client, 1));
            let history = scope.spawn(|| history_reads::list(&client, None, 3, true));
            (stats.join(), queue.join(), history.join())
        });
        let stats = stats.unwrap_or(Err("REQUEST_FAILED"));
        let queue = queue.unwrap_or(Err("REQUEST_FAILED"));
        let history = history.unwrap_or(Err("REQUEST_FAILED"));
        client.terminal(None)?;
        if stats.is_err() && queue.is_err() && history.is_err() {
            return Err(stats.err().unwrap_or("REQUEST_FAILED"));
        }
        let degraded = stats.as_ref().map_or(true, |(value, status)| {
            *status != 0 || value["total_played_status"] != "present"
        }) || queue.as_ref().map_or(true, |queue| queue.revision_changed)
            || history.as_ref().map_or(true, |(_, status)| *status != 0);
        let mut recent = history
            .as_ref()
            .ok()
            .map(|(value, _)| value["rows"].clone())
            .unwrap_or(Value::Null);
        if let Some(rows) = recent.as_array_mut() {
            for row in rows {
                if let Some(row) = row.as_object_mut() {
                    row.retain(|key, _| history_snapshot::DEFAULT_FIELDS.contains(&key.as_str()));
                }
            }
        }
        let total = stats.as_ref().ok().map(|(value, _)| value);
        Ok(
            json!({"bin":bin,"description":"Xiaoyuzhou listening and podcast command line interface", "status":"authenticated", "authenticated":true,
            "total_played_seconds":total.map(|value| value["total_played_seconds"].clone()),
            "total_played_formatted":total.map(|value| value["total_played_formatted"].clone()),
            "queue_count":queue.as_ref().ok().map(|queue| queue.ids.len()),
            "queue_has_more":queue.as_ref().ok().map(|queue| queue.has_more),
            "recent_history":recent,"degraded":degraded,"guidance":current_guidance()?}),
        )
    })();
    match result {
        Ok(mut value) => {
            let object = value.as_object_mut().unwrap();
            let path = object.remove("bin").unwrap();
            let description = object.remove("description").unwrap();
            let output = match format {
                Format::Toon => format!(
                    "{}{}{}",
                    render(&json!({"bin":path}), format),
                    render(&json!({"description":description}), format),
                    render(&value, format)
                ),
                Format::Json => {
                    let rest = serde_json::to_string(object).unwrap();
                    format!(
                        "{{\"bin\":{},\"description\":{},{}\n",
                        serde_json::to_string(&path).unwrap(),
                        serde_json::to_string(&description).unwrap(),
                        &rest[1..]
                    )
                }
            };
            (output, 0)
        }
        Err(code) => error(
            "Home summary could not be read".into(),
            account_error_hint(code),
            format,
            code,
            1,
        ),
    }
}

fn episode_list_command(
    args: &[&str],
    format: Format,
    services: &mut impl AuthServices,
) -> (String, u8) {
    let inbox = args[0] == "inbox";
    if (args.len() == 2 && matches!(args[1], "--help" | "-h"))
        || (args.len() == 3 && args[1] == "list" && matches!(args[2], "--help" | "-h"))
    {
        return (
            render(
                &json!({"usage":if inbox { "xyz-axi inbox list [--limit N] [--cursor TOKEN] [--fields LIST]" } else { "xyz-axi recommendations list --kind hot|trending|new [--max-pages N] [--fields LIST] | xyz-axi recommendations list --kind editor|for-you [--cursor TOKEN] [--max-pages N] [--fields LIST]" }, "description":if inbox { "Read subscription updates" } else { "Read recommended episodes" }, "fields":episode_lists::ALLOWED_FIELDS.iter().copied().filter(|field| !inbox || *field != "rank").collect::<Vec<_>>(),"default_fields":episode_lists::DEFAULT_FIELDS}),
                format,
            ),
            0,
        );
    }
    let invalid = |reason: String| {
        error(
            reason,
            if inbox {
                "Valid flags: --limit, --cursor, --fields, --format, --help"
            } else {
                "Valid flags: --kind, --cursor, --max-pages, --fields, --format, --help"
            },
            format,
            "VALIDATION_ERROR",
            2,
        )
    };
    if args.get(1) != Some(&"list") {
        return invalid("Expected list subcommand".into());
    }
    let mut kind = None;
    let mut limit = None;
    let mut budget = None;
    let mut cursor = None;
    let mut fields = None;
    let mut i = 2;
    while i < args.len() {
        let Some(value) = args
            .get(i + 1)
            .copied()
            .filter(|v| !v.is_empty() && !v.starts_with('-'))
        else {
            return invalid(format!("Missing value for {}", args[i]));
        };
        match args[i] {
            "--kind"
                if !inbox
                    && kind.is_none()
                    && ["hot", "trending", "new", "editor", "for-you"].contains(&value) =>
            {
                kind = Some(value)
            }
            "--cursor" if cursor.is_none() => {
                let valid = if inbox {
                    episode_lists::valid_inbox_cursor(value)
                } else {
                    crate::cursor::decode(value).is_ok()
                };
                if !valid {
                    return invalid("Invalid --cursor".into());
                }
                cursor = Some(value);
            }
            "--limit" if inbox && limit.is_none() => match value.parse::<usize>() {
                Ok(n @ 1..=100) => limit = Some(n),
                _ => return invalid("--limit requires 1 to 100".into()),
            },
            "--max-pages" if !inbox && budget.is_none() => match value.parse::<usize>() {
                Ok(n @ 1..=8) => budget = Some(n),
                _ => return invalid("--max-pages requires 1 to 8".into()),
            },
            "--fields" if fields.is_none() => fields = Some(value),
            _ => return invalid(format!("Unknown, duplicate or invalid option: {}", args[i])),
        }
        i += 2;
    }
    if !inbox && kind.is_none() {
        return invalid("--kind is required".into());
    }
    if cursor.is_some() && matches!(kind, Some("hot" | "trending" | "new")) {
        return invalid("--cursor is only supported for editor and for-you".into());
    }
    let fields: Vec<_> = fields
        .map(|v| v.split(',').collect())
        .unwrap_or_else(|| episode_lists::DEFAULT_FIELDS.to_vec());
    let mut seen = std::collections::HashSet::new();
    if fields.is_empty()
        || fields.iter().any(|field| {
            !episode_lists::ALLOWED_FIELDS.contains(field)
                || (inbox && *field == "rank")
                || !seen.insert(*field)
        })
    {
        return invalid("Invalid --fields".into());
    }
    let result = (|| {
        let client = services.open_client()?;
        if inbox {
            episode_lists::inbox(&client, limit.unwrap_or(20), cursor, &fields)
        } else {
            episode_lists::recommendations(
                &client,
                kind.unwrap(),
                cursor,
                budget.unwrap_or(1),
                &fields,
            )
        }
    })();
    match result {
        Ok(value) => (render(&value, format), 0),
        Err("INBOX_PAGE_CHANGED") => error(
            "Subscription updates changed while paging".into(),
            "Run xyz-axi inbox list without --cursor to start from the latest updates",
            format,
            "INBOX_PAGE_CHANGED",
            1,
        ),
        Err(code) => error(
            "Episode list could not be read".into(),
            account_error_hint(code),
            format,
            code,
            1,
        ),
    }
}

fn account_history(
    args: &[&str],
    format: Format,
    services: &mut impl AuthServices,
) -> (String, u8) {
    const DEFAULT: &[&str] = &["eid", "title", "podcast_title", "progress_seconds"];
    const ALLOWED: &[&str] = &[
        "eid",
        "title",
        "podcast_title",
        "progress_seconds",
        "progress_status",
        "duration_seconds",
        "is_finished",
        "played_at",
    ];
    let recent = args[1] == "recent";
    let summary = args[1] == "summary";
    if args.len() == 3 && matches!(args[2], "--help" | "-h") {
        return (
            render(
                &json!({"usage":format!("xyz-axi history {} [--fields LIST] [--input FILE]",args[1]),"description":"Read listening history and playback progress","fields":ALLOWED,"default_fields":DEFAULT}),
                format,
            ),
            0,
        );
    }
    let invalid = |reason: String| {
        error(
            reason,
            if summary {
                "Valid flags: --max-pages, --format, --help"
            } else if recent {
                "Valid flags: --fields, --format, --help"
            } else {
                "Valid flags: --limit, --cursor, --fields, --format, --help"
            },
            format,
            "VALIDATION_ERROR",
            2,
        )
    };
    let mut limit = None;
    let mut cursor = None;
    let mut fields = None;
    let mut max_pages = None;
    let mut i = 2;
    while i < args.len() {
        let Some(value) = args
            .get(i + 1)
            .copied()
            .filter(|v| !v.is_empty() && !v.starts_with('-'))
        else {
            return invalid(format!("Missing value for {}", args[i]));
        };
        match args[i] {
            "--limit" if !recent && !summary && limit.is_none() => match value.parse::<usize>() {
                Ok(n @ 1..=100) => limit = Some(n),
                _ => return invalid("--limit requires 1 to 100".into()),
            },
            "--cursor"
                if !recent
                    && !summary
                    && cursor.is_none()
                    && crate::cursor::decode(value)
                        .ok()
                        .is_some_and(|v| v.is_string()) =>
            {
                cursor = Some(value)
            }
            "--max-pages" if summary && max_pages.is_none() => match value.parse::<usize>() {
                Ok(n @ 1..=20) => max_pages = Some(n),
                _ => return invalid("--max-pages requires 1 to 20".into()),
            },
            "--fields" if !summary && fields.is_none() => fields = Some(value),
            _ => return invalid(format!("Unknown or duplicate option: {}", args[i])),
        }
        i += 2;
    }
    let fields: Vec<_> = fields
        .map(|v| v.split(',').collect())
        .unwrap_or_else(|| DEFAULT.to_vec());
    let mut seen = std::collections::HashSet::new();
    if fields.is_empty()
        || fields
            .iter()
            .any(|field| !ALLOWED.contains(field) || !seen.insert(*field))
    {
        return invalid("Invalid --fields".into());
    }
    let result = (|| {
        let client = services.open_client()?;
        if summary {
            history_reads::summary(&client, max_pages.unwrap_or(2))
        } else {
            history_reads::list(
                &client,
                cursor,
                if recent { 1 } else { limit.unwrap_or(20) },
                recent,
            )
        }
    })();
    match result {
        Ok((mut value, status)) => {
            if let Some(token) = value.get("next_cursor").and_then(Value::as_str) {
                value["help"] = json!([format!(
                    "xyz-axi history list --limit {} --fields {} --cursor {}",
                    limit.unwrap_or(20),
                    fields.join(","),
                    token
                )]);
            }
            if let Some(rows) = value.get_mut("rows").and_then(Value::as_array_mut) {
                for row in rows {
                    if let Some(obj) = row.as_object_mut() {
                        obj.retain(|name, _| fields.contains(&name.as_str()));
                    }
                }
            }
            (render(&value, format), status)
        }
        Err(code) => error(
            "Listening history could not be read".into(),
            account_error_hint(code),
            format,
            code,
            1,
        ),
    }
}

fn account_queue(args: &[&str], format: Format, services: &mut impl AuthServices) -> (String, u8) {
    const DEFAULT: &[&str] = &["eid", "title", "podcast_title", "remaining_seconds"];
    const ALLOWED: &[&str] = &[
        "eid",
        "title",
        "podcast_title",
        "remaining_seconds",
        "progress_seconds",
        "progress_status",
        "duration_seconds",
    ];
    if args == ["queue", "list", "--help"] || args == ["queue", "list", "-h"] {
        return (
            render(
                &json!({"usage":"xyz-axi queue list [--limit N] [--fields LIST] [--format toon|json]", "description":"List queued episodes with remaining duration", "fields":ALLOWED, "default_fields":DEFAULT, "limit":"1 to 100, default 20"}),
                format,
            ),
            0,
        );
    }
    let invalid = |reason: String| {
        error(
            reason,
            "Valid flags: --limit, --fields, --format, --help",
            format,
            "VALIDATION_ERROR",
            2,
        )
    };
    let mut limit = None;
    let mut fields = None;
    let mut i = 2;
    while i < args.len() {
        let Some(value) = args
            .get(i + 1)
            .copied()
            .filter(|v| !v.is_empty() && !v.starts_with('-'))
        else {
            return invalid(format!("Missing value for {}", args[i]));
        };
        match args[i] {
            "--limit" if limit.is_none() => match value.parse::<usize>() {
                Ok(n @ 1..=100) => limit = Some(n),
                _ => return invalid("--limit requires 1 to 100".into()),
            },
            "--fields" if fields.is_none() => fields = Some(value),
            _ => return invalid(format!("Unknown or duplicate option: {}", args[i])),
        }
        i += 2;
    }
    let fields: Vec<_> = fields
        .map(|v| v.split(',').collect())
        .unwrap_or_else(|| DEFAULT.to_vec());
    let mut seen = std::collections::HashSet::new();
    if fields.is_empty()
        || fields
            .iter()
            .any(|field| !ALLOWED.contains(field) || !seen.insert(*field))
    {
        return invalid("Invalid --fields".into());
    }
    let result = (|| {
        let client = services.open_client()?;
        queue_reads::list(&client, limit.unwrap_or(20))
    })();
    match result {
        Ok((mut value, status)) => {
            if let Some(rows) = value.get_mut("rows").and_then(Value::as_array_mut) {
                for row in rows {
                    if let Some(obj) = row.as_object_mut() {
                        obj.retain(|name, _| fields.contains(&name.as_str()));
                    }
                }
            }
            (render(&value, format), status)
        }
        Err(code) => error(
            "Playback queue could not be read".into(),
            account_error_hint(code),
            format,
            code,
            1,
        ),
    }
}

fn account_stats(args: &[&str], format: Format, services: &mut impl AuthServices) -> (String, u8) {
    const DEFAULT: &[&str] = &[
        "source",
        "total_played_seconds",
        "total_played_formatted",
        "total_played_status",
    ];
    const ALLOWED: &[&str] = &[
        "source",
        "total_played_seconds",
        "total_played_formatted",
        "total_played_status",
        "subscription_count",
        "following_count",
        "follower_count",
        "uid_present",
    ];
    if args == ["stats", "--help"] || args == ["stats", "-h"] {
        return (
            render(
                &json!({"description":"Read account listening statistics", "usage":"xyz-axi stats [--fields LIST] [--format toon|json]", "fields":ALLOWED,"default_fields":DEFAULT,"examples":["xyz-axi stats","xyz-axi stats --fields total_played_seconds"]}),
                format,
            ),
            0,
        );
    }
    let fields: Vec<&str> = match args {
        ["stats"] => DEFAULT.to_vec(),
        ["stats", "--fields", fields] => fields.split(',').collect(),
        _ => {
            return error(
                format!(
                    "Unknown or unsupported stats argument: {}",
                    args.get(1).unwrap_or(&"")
                ),
                "Valid flags: --fields, --format, --help",
                format,
                "VALIDATION_ERROR",
                2,
            );
        }
    };
    let mut seen = std::collections::HashSet::new();
    if fields.is_empty()
        || fields
            .iter()
            .any(|field| !ALLOWED.contains(field) || !seen.insert(*field))
    {
        return error(
            "Invalid --fields".into(),
            "Use xyz-axi stats --help for valid fields",
            format,
            "VALIDATION_ERROR",
            2,
        );
    }
    let result = (|| {
        let client = services.open_client()?;
        account_reads::stats(&client)
    })();
    match result {
        Ok((value, status)) => {
            let mut selected = serde_json::Map::new();
            for field in fields {
                selected.insert(field.into(), value[field].clone());
            }
            (render(&Value::Object(selected), format), status)
        }
        Err(code) => error(
            "Account statistics could not be read".into(),
            account_error_hint(code),
            format,
            code,
            1,
        ),
    }
}

fn local_history(args: &[&str], format: Format) -> (String, u8) {
    let invalid = |message: &str| {
        error(
            message.into(),
            match args.get(1).copied() {
                Some("summary") => "Valid flags: --input, --format, --help",
                Some("recent") => "Valid flags: --input, --fields, --format, --help",
                _ => "Valid flags: --input, --limit, --fields, --format, --help",
            },
            format,
            "VALIDATION_ERROR",
            2,
        )
    };
    let Some(action @ ("list" | "recent" | "summary")) = args.get(1).copied() else {
        return invalid("Unknown history command");
    };
    let mut input = None;
    let mut fields = None;
    let mut limit = if action == "recent" { 1 } else { 20 };
    let mut limit_seen = false;
    let mut index = 2;
    while index < args.len() {
        let Some(value) = args
            .get(index + 1)
            .copied()
            .filter(|v| !v.is_empty() && !v.starts_with("--"))
        else {
            return invalid(&format!("Missing value for {}", args[index]));
        };
        match args[index] {
            "--input" if input.is_none() && !value.contains("://") => input = Some(value),
            "--fields" if fields.is_none() && action != "summary" => fields = Some(value),
            "--limit" if !limit_seen && action == "list" => {
                let Ok(number @ 1..=100) = value.parse::<usize>() else {
                    return invalid("--limit requires 1 to 100");
                };
                limit = number;
                limit_seen = true;
            }
            _ => {
                return invalid(&format!(
                    "Unknown or incompatible history option: {}",
                    args[index]
                ));
            }
        }
        index += 2;
    }
    let Some(input) = input else {
        return invalid("--input requires a local file");
    };
    let selected: Vec<&str> = fields
        .map(|v| v.split(',').collect())
        .unwrap_or_else(|| history_snapshot::DEFAULT_FIELDS.to_vec());
    if !history_snapshot::valid_fields(&selected) {
        return invalid("Invalid --fields");
    }
    let bytes = match snapshot_file::read(std::path::Path::new(input)) {
        Ok(bytes) => bytes,
        Err(reason) => {
            return error(
                reason.into(),
                "Choose a regular local 1.0.0 export file no larger than 10 MiB",
                format,
                "LOCAL_IO_ERROR",
                1,
            );
        }
    };
    let snapshot = match history_snapshot::Snapshot::parse(&bytes) {
        Ok(snapshot) => snapshot,
        Err(reason) => {
            return error(
                reason.into(),
                "Choose a valid 1.0.0 export",
                format,
                "LOCAL_IO_ERROR",
                1,
            );
        }
    };
    let result = if action == "summary" {
        Ok(snapshot.summary())
    } else {
        snapshot.list(limit, &selected, action == "recent")
    };
    match result {
        Ok((value, status)) => (render(&value, format), status),
        Err(reason) => invalid(reason),
    }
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
    type SharedSession = std::sync::Arc<std::sync::Mutex<Option<(u64, Vec<u8>)>>>;
    type CapturedWrite = (Option<String>, Option<Vec<u8>>, reqwest::header::HeaderMap);
    use super::*;
    struct MemoryAuth {
        active: bool,
        client_calls: usize,
        callback_calls: usize,
    }
    impl AuthServices for MemoryAuth {
        fn open_client(&mut self) -> Result<CliClient, &'static str> {
            self.client_calls += 1;
            Err("NOT_LOGGED_IN")
        }
        fn login(&mut self, replace: bool) -> Result<(), &'static str> {
            self.callback_calls += 1;
            if self.active && !replace {
                return Err("SESSION_EXISTS");
            }
            self.active = true;
            Ok(())
        }
        fn status(&mut self) -> Result<(bool, bool), &'static str> {
            self.callback_calls += 1;
            Ok((self.active, false))
        }
        fn logout(&mut self) -> Result<bool, &'static str> {
            self.callback_calls += 1;
            Ok(std::mem::replace(&mut self.active, false))
        }
    }
    fn args(parts: &[&str]) -> Vec<String> {
        parts.iter().map(|s| (*s).to_owned()).collect()
    }

    #[test]
    fn pending_entries_do_not_call_authentication() {
        let mut auth = MemoryAuth {
            active: false,
            client_calls: 0,
            callback_calls: 0,
        };
        for input in [
            vec!["queue", "add", "-invalid"],
            vec!["--xyz-axi-ambient-context"],
            vec!["--xyz-axi-ambient-context", "--xyz-axi-managed-hook"],
            vec!["--xyz-axi-ambient-context", "auth", "status"],
        ] {
            run(&args(&input), false, &mut auth);
        }
        assert_eq!(auth.client_calls, 0);
        assert_eq!(auth.callback_calls, 0);
    }

    #[test]
    fn approved_write_dispatch_uses_shared_account_transport() {
        use std::sync::{Arc, Mutex};
        #[derive(Clone)]
        struct Store(SharedSession, Arc<std::sync::atomic::AtomicUsize>);
        impl coordination::CredentialStore for Store {
            fn load(&self) -> Result<Option<(u64, Vec<u8>)>, ()> {
                self.1.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                Ok(self.0.lock().unwrap().clone())
            }
            fn save(&self, generation: u64, data: &[u8]) -> Result<(), ()> {
                *self.0.lock().unwrap() = Some((generation, data.to_vec()));
                Ok(())
            }
            fn delete(&self) -> Result<bool, ()> {
                Ok(self.0.lock().unwrap().take().is_some())
            }
        }
        struct Fixture {
            dir: tempfile::TempDir,
            store: Store,
            calls: Arc<Mutex<Vec<String>>>,
            queued: Arc<Mutex<bool>>,
            revision: Arc<Mutex<u32>>,
            always_conflict: Arc<Mutex<bool>>,
            expire_operation: Option<network::Operation>,
            repeated_401: bool,
            failure_mode: Option<&'static str>,
            writes: Arc<Mutex<Vec<CapturedWrite>>>,
        }
        impl AuthServices for Fixture {
            fn login(&mut self, _: bool) -> Result<(), &'static str> {
                unreachable!()
            }
            fn status(&mut self) -> Result<(bool, bool), &'static str> {
                unreachable!()
            }
            fn logout(&mut self) -> Result<bool, &'static str> {
                unreachable!()
            }
            fn open_client(&mut self) -> Result<CliClient, &'static str> {
                let calls = self.calls.clone();
                let queued = self.queued.clone();
                let revision = self.revision.clone();
                let always_conflict = self.always_conflict.clone();
                let expire_operation = self.expire_operation;
                let repeated_401 = self.repeated_401;
                let failure_mode = self.failure_mode;
                let other_login_store = self.store.clone();
                let other_login_dir = self.dir.path().to_path_buf();
                let writes = self.writes.clone();
                let send: CliTransport = Box::new(move |op, query, headers, body| {
                    if matches!(
                        op,
                        network::Operation::PlaylistPatch
                            | network::Operation::PlaybackProgressUpdate
                    ) {
                        let mut seen = writes.lock().unwrap();
                        let mut stable_headers = headers.clone();
                        stable_headers.remove("x-jike-access-token");
                        seen.push((query.map(str::to_owned), body.clone(), stable_headers));
                        if failure_mode == Some("challenge") {
                            calls.lock().unwrap().push("challenge".into());
                            return Ok(network::ApiResponse {
                                status: 409,
                                headers: Default::default(),
                                body: br#"{"code":1003.0}"#.to_vec(),
                            });
                        }
                        if failure_mode == Some("service-failure") {
                            calls.lock().unwrap().push("service-failure".into());
                            return Ok(network::ApiResponse {
                                status: 500,
                                headers: Default::default(),
                                body: br#"{"data":{}}"#.to_vec(),
                            });
                        }
                        if failure_mode == Some("changed-login") && seen.len() == 1 {
                            let replacement = json!({"accessToken":"other-access","refreshToken":"other-refresh","deviceId":"other-device"});
                            coordination::commit(
                                &other_login_dir,
                                &other_login_store,
                                1,
                                true,
                                &serde_json::to_vec(&replacement).unwrap(),
                            )
                            .unwrap();
                            calls.lock().unwrap().push("changed-login".into());
                            return Ok(network::ApiResponse {
                                status: 401,
                                headers: Default::default(),
                                body: br#"{"code":401}"#.to_vec(),
                            });
                        }
                        if matches!(
                            failure_mode,
                            Some("contradictory" | "ambiguous" | "timeout")
                        ) {
                            calls.lock().unwrap().push("failed-write".into());
                            return match failure_mode.unwrap() {
                                "timeout" => Err("NETWORK_ERROR"),
                                "contradictory" => Ok(network::ApiResponse {
                                    status: 409,
                                    headers: Default::default(),
                                    body: br#"{"data":{"kind":"ACK"}}"#.to_vec(),
                                }),
                                _ => Ok(network::ApiResponse {
                                    status: 200,
                                    headers: Default::default(),
                                    body: b"not json".to_vec(),
                                }),
                            };
                        }
                        if expire_operation.is_some_and(|target| {
                            std::mem::discriminant(&target) == std::mem::discriminant(&op)
                        }) && (seen.len() == 1 || repeated_401)
                        {
                            calls.lock().unwrap().push("expired".into());
                            return Ok(network::ApiResponse {
                                status: 401,
                                headers: Default::default(),
                                body: br#"{"code":401}"#.to_vec(),
                            });
                        }
                    }
                    let value = match op {
                        network::Operation::RefreshToken => {
                            calls.lock().unwrap().push("refresh".into());
                            json!({"x-jike-access-token":"fixture-new-access","x-jike-refresh-token":"fixture-new-refresh"})
                        }
                        network::Operation::PlaylistPull => {
                            calls.lock().unwrap().push("pull".into());
                            if failure_mode == Some("readback") && *queued.lock().unwrap() {
                                return Err("NETWORK_ERROR");
                            }
                            let list = if *queued.lock().unwrap() {
                                vec!["episode123"]
                            } else {
                                vec![]
                            };
                            let sha = format!("rev-{}", *revision.lock().unwrap());
                            json!({"data":{"list":list,"sha":sha}})
                        }
                        network::Operation::PlaylistPatch => {
                            assert_eq!(headers["x-jike-device-name"], "xyz-axi");
                            assert_eq!(query, None);
                            let patch: Value =
                                serde_json::from_slice(body.as_ref().unwrap()).unwrap();
                            let mut revision = revision.lock().unwrap();
                            assert_eq!(patch["base"], format!("rev-{}", *revision));
                            if *revision == 1 || *always_conflict.lock().unwrap() {
                                calls.lock().unwrap().push("conflict".into());
                                *revision += 1;
                                return Ok(network::ApiResponse {
                                    status: 409,
                                    headers: Default::default(),
                                    body: Vec::new(),
                                });
                            }
                            let mut current = queued.lock().unwrap();
                            if *current {
                                assert_eq!(
                                    patch["ops"],
                                    json!([{"action":"rem","item":"episode123","pos":0}])
                                );
                                calls.lock().unwrap().push("remove".into());
                            } else {
                                assert_eq!(
                                    patch["ops"],
                                    json!([{"action":"add","item":"episode123","pos":0}])
                                );
                                calls.lock().unwrap().push("add".into());
                            }
                            *current = !*current;
                            *revision += 1;
                            json!({"data":{"kind":"ACK","id":patch["id"],"sha":format!("rev-{}", *revision)}})
                        }
                        network::Operation::EpisodeGet => {
                            assert_eq!(query, Some("episode123"));
                            calls.lock().unwrap().push("episode".into());
                            json!({"data":{"eid":"episode123","pid":"podcast123","duration":3600}})
                        }
                        network::Operation::PlaybackProgressUpdate => {
                            assert!(
                                chrono::DateTime::parse_from_rfc3339(
                                    headers.get("local-time").unwrap().to_str().unwrap()
                                )
                                .is_ok()
                            );
                            let data: Value =
                                serde_json::from_slice(body.as_ref().unwrap()).unwrap();
                            assert_eq!(data["data"][0]["eid"], "episode123");
                            assert_eq!(data["data"][0]["progress"], 120);
                            calls.lock().unwrap().push("update".into());
                            json!({"data":{}})
                        }
                        _ => panic!("unexpected request"),
                    };
                    Ok(network::ApiResponse {
                        status: 200,
                        headers: Default::default(),
                        body: serde_json::to_vec(&value).unwrap(),
                    })
                });
                connect_account_client(self.dir.path(), Box::new(self.store.clone()), send)
            }
        }
        let dir = tempfile::tempdir().unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        }
        let store = Store(
            Arc::new(Mutex::new(None)),
            Arc::new(std::sync::atomic::AtomicUsize::new(0)),
        );
        let session = json!({"accessToken":"fixture-access","refreshToken":"fixture-refresh","deviceId":"fixture-device"});
        coordination::commit(
            dir.path(),
            &store,
            0,
            false,
            &serde_json::to_vec(&session).unwrap(),
        )
        .unwrap();
        let calls = Arc::new(Mutex::new(Vec::new()));
        let credential_reads = store.1.clone();
        let mut fixture = Fixture {
            dir,
            store,
            calls: calls.clone(),
            queued: Arc::new(Mutex::new(false)),
            revision: Arc::new(Mutex::new(1)),
            always_conflict: Arc::new(Mutex::new(false)),
            expire_operation: None,
            repeated_401: false,
            failure_mode: None,
            writes: Arc::new(Mutex::new(Vec::new())),
        };
        let reads_before = credential_reads.load(std::sync::atomic::Ordering::SeqCst);
        for command in [
            vec!["progress", "set", "episode123", "--seconds", "-1"],
            vec!["progress", "set", "episode123", "--seconds", "120", "extra"],
        ] {
            let (_, code) = run(&args(&command), false, &mut fixture);
            assert_eq!(code, 2);
            assert_eq!(
                credential_reads.load(std::sync::atomic::Ordering::SeqCst),
                reads_before
            );
            assert!(calls.lock().unwrap().is_empty());
        }
        let (output, code) = run(
            &args(&["queue", "remove", "episode123", "--format", "json"]),
            false,
            &mut fixture,
        );
        assert_eq!(code, 0);
        assert_eq!(
            serde_json::from_str::<Value>(&output).unwrap()["status"],
            "noop"
        );
        let (output, code) = run(
            &args(&[
                "progress",
                "set",
                "episode123",
                "--seconds",
                "120",
                "--format",
                "json",
            ]),
            false,
            &mut fixture,
        );
        assert_eq!(code, 0);
        assert_eq!(
            serde_json::from_str::<Value>(&output).unwrap()["status"],
            "updated"
        );
        for action in ["add", "remove"] {
            let (output, code) = run(
                &args(&["queue", action, "episode123", "--format", "json"]),
                false,
                &mut fixture,
            );
            assert_eq!(code, 0, "{output}");
            let result: Value = serde_json::from_str(&output).unwrap();
            assert_eq!(
                result["status"],
                if action == "add" { "added" } else { "removed" }
            );
            assert_eq!(
                result["sha"],
                if action == "add" { "rev-3" } else { "rev-4" }
            );
            assert_eq!(result["attempts"], if action == "add" { 2 } else { 1 });
        }
        let (output, code) = run(
            &args(&[
                "progress",
                "set",
                "--seconds",
                "120",
                "episode123",
                "--format",
                "json",
            ]),
            false,
            &mut fixture,
        );
        assert_eq!(code, 0, "{output}");
        assert_eq!(
            serde_json::from_str::<Value>(&output).unwrap()["status"],
            "updated"
        );
        assert_eq!(
            *calls.lock().unwrap(),
            [
                "pull", "episode", "update", "pull", "conflict", "pull", "add", "pull", "pull",
                "remove", "pull", "episode", "update"
            ]
        );
        calls.lock().unwrap().clear();
        *fixture.always_conflict.lock().unwrap() = true;
        let (output, code) = run(
            &args(&["queue", "add", "episode123", "--format", "json"]),
            false,
            &mut fixture,
        );
        assert_eq!(code, 1, "{output}");
        assert!(output.contains("PLAYLIST_CONFLICT"));
        assert_eq!(
            *calls.lock().unwrap(),
            ["pull", "conflict", "pull", "conflict", "pull", "conflict"]
        );
        for (operation, command, expected_calls) in [
            (
                network::Operation::PlaylistPatch,
                vec!["queue", "add", "episode123", "--format", "json"],
                vec!["pull", "expired", "refresh", "add", "pull"],
            ),
            (
                network::Operation::PlaybackProgressUpdate,
                vec![
                    "progress",
                    "set",
                    "episode123",
                    "--seconds",
                    "120",
                    "--format",
                    "json",
                ],
                vec!["episode", "expired", "refresh", "update"],
            ),
        ] {
            for repeated_401 in [false, true] {
                let dir = tempfile::tempdir().unwrap();
                #[cfg(unix)]
                {
                    use std::os::unix::fs::PermissionsExt;
                    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700))
                        .unwrap();
                }
                let store = Store(
                    Arc::new(Mutex::new(None)),
                    Arc::new(std::sync::atomic::AtomicUsize::new(0)),
                );
                coordination::commit(
                    dir.path(),
                    &store,
                    0,
                    false,
                    &serde_json::to_vec(&session).unwrap(),
                )
                .unwrap();
                let calls = Arc::new(Mutex::new(Vec::new()));
                let writes = Arc::new(Mutex::new(Vec::new()));
                let mut fixture = Fixture {
                    dir,
                    store,
                    calls: calls.clone(),
                    queued: Arc::new(Mutex::new(false)),
                    revision: Arc::new(Mutex::new(2)),
                    always_conflict: Arc::new(Mutex::new(false)),
                    expire_operation: Some(operation),
                    repeated_401,
                    failure_mode: None,
                    writes: writes.clone(),
                };
                let (output, code) = run(&args(&command), false, &mut fixture);
                if repeated_401 {
                    assert_eq!(code, 1, "{output}");
                    assert!(output.contains("AUTH_EXPIRED"));
                    assert_eq!(
                        *calls.lock().unwrap(),
                        [expected_calls[0], "expired", "refresh", "expired"]
                    );
                } else {
                    assert_eq!(code, 0, "{output}");
                    assert_eq!(*calls.lock().unwrap(), expected_calls);
                }
                let writes = writes.lock().unwrap();
                assert_eq!(writes.len(), 2);
                assert_eq!(writes[0], writes[1]);
            }
        }
        for mode in [
            "contradictory",
            "ambiguous",
            "timeout",
            "readback",
            "changed-login",
            "challenge",
            "service-failure",
        ] {
            for progress in [false, true] {
                if (progress && matches!(mode, "readback" | "challenge"))
                    || (!progress && mode == "service-failure")
                {
                    continue;
                }
                let dir = tempfile::tempdir().unwrap();
                #[cfg(unix)]
                {
                    use std::os::unix::fs::PermissionsExt;
                    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700))
                        .unwrap();
                }
                let store = Store(
                    Arc::new(Mutex::new(None)),
                    Arc::new(std::sync::atomic::AtomicUsize::new(0)),
                );
                coordination::commit(
                    dir.path(),
                    &store,
                    0,
                    false,
                    &serde_json::to_vec(&session).unwrap(),
                )
                .unwrap();
                let calls = Arc::new(Mutex::new(Vec::new()));
                let writes = Arc::new(Mutex::new(Vec::new()));
                let mut fixture = Fixture {
                    dir,
                    store,
                    calls: calls.clone(),
                    queued: Arc::new(Mutex::new(false)),
                    revision: Arc::new(Mutex::new(2)),
                    always_conflict: Arc::new(Mutex::new(false)),
                    expire_operation: None,
                    repeated_401: false,
                    failure_mode: Some(mode),
                    writes: writes.clone(),
                };
                let command = if progress {
                    vec![
                        "progress",
                        "set",
                        "episode123",
                        "--seconds",
                        "120",
                        "--format",
                        "json",
                    ]
                } else {
                    vec!["queue", "add", "episode123", "--format", "json"]
                };
                let (output, code) = run(&args(&command), false, &mut fixture);
                assert_eq!(code, 1, "{mode}: {output}");
                if mode == "changed-login" {
                    assert!(output.contains("SESSION_CHANGED"), "{output}");
                } else if mode == "challenge" {
                    assert!(output.contains("CHALLENGE_REQUIRED"), "{output}");
                } else if mode == "service-failure" {
                    assert!(output.contains("REQUEST_FAILED"), "{output}");
                }
                let expected = if mode == "readback" {
                    vec!["pull", "add", "pull"]
                } else if matches!(mode, "changed-login" | "challenge" | "service-failure") {
                    vec![if progress { "episode" } else { "pull" }, mode]
                } else if progress {
                    vec!["episode", "failed-write"]
                } else {
                    vec!["pull", "failed-write"]
                };
                assert_eq!(*calls.lock().unwrap(), expected, "{mode}");
                assert_eq!(writes.lock().unwrap().len(), 1, "{mode}");
            }
        }
    }

    #[cfg(unix)]
    #[test]
    fn approved_local_history_uses_snapshot_without_authentication() {
        let dir = tempfile::tempdir().unwrap();
        let path = std::fs::canonicalize(dir.path())
            .unwrap()
            .join("history.json");
        std::fs::write(&path, br#"{"schemaVersion":"1.0.0","exportedAt":"2026-01-02T00:00:00Z","metadata":{"sources":{"playHistory":{"pagesSucceeded":1,"rowCount":1,"hasMore":false,"hasMoreState":"exhausted","stopReason":"exhausted"}}},"records":{"playHistory":[{"eid":"ep-a","title":"First episode"}],"episodeProgress":[{"eid":"ep-a","recordStatus":"returned","progressSeconds":0,"fieldStates":{"progressSeconds":"present"}}]}}"#).unwrap();
        let mut auth = MemoryAuth {
            active: false,
            client_calls: 0,
            callback_calls: 0,
        };
        let (output, code) = run(
            &args(&[
                "history",
                "list",
                "--input",
                path.to_str().unwrap(),
                "--format",
                "json",
            ]),
            false,
            &mut auth,
        );
        assert_eq!(code, 0);
        let value: Value = serde_json::from_str(&output).unwrap();
        assert_eq!(value["rows"][0]["eid"], "ep-a");
        assert_eq!(value["rows"][0]["progress_seconds"], 0);
        assert_eq!(value["rows"][0].as_object().unwrap().len(), 4);
        assert!(!auth.active);
        assert_eq!(auth.client_calls, 0);
    }

    #[test]
    fn approved_invalid_reads_do_not_open_account_services() {
        let mut auth = MemoryAuth {
            active: false,
            client_calls: 0,
            callback_calls: 0,
        };
        for command in [
            vec!["history", "list", "--fields", "bad"],
            vec!["history", "list", "--cursor", "raw-server-cursor"],
            vec!["inbox", "list", "--limit", "0"],
            vec!["stats", "--bogus", "x"],
        ] {
            let (_, code) = run(&args(&command), false, &mut auth);
            assert_eq!(code, 2, "{command:?}");
        }
        for (command, includes, excludes) in [
            (
                vec!["history", "summary", "--bogus", "x"],
                "--max-pages",
                "--limit",
            ),
            (
                vec![
                    "history",
                    "summary",
                    "--input",
                    "export.json",
                    "--bogus",
                    "x",
                ],
                "--input",
                "--fields",
            ),
            (
                vec!["history", "recent", "--bogus", "x"],
                "--fields",
                "--cursor",
            ),
        ] {
            let (output, status) = run(&args(&command), false, &mut auth);
            assert_eq!(status, 2);
            assert!(output.contains(includes), "{output}");
            assert!(!output.contains(excludes), "{output}");
        }
        assert_eq!(auth.client_calls, 0);
    }

    #[test]
    fn approved_home_guidance_survives_episode_wording_changes() {
        let text = include_str!("skill_guidance.md").replace(
            "Run `xyz-axi episode --help`",
            "Explore `xyz-axi episode --help`",
        );
        let result = guidance_from(&text);
        assert!(result.is_ok());
        let guidance = result.unwrap();
        assert!(guidance.contains("Explore `xyz-axi episode --help`"));
        assert!(guidance.contains("xyz-axi transcript --help"));
        assert!(!guidance.contains("xyz-axi queue add --help"));
    }

    #[test]
    fn approved_help_lists_available_commands_and_scoped_options() {
        let mut auth = MemoryAuth {
            active: false,
            client_calls: 0,
            callback_calls: 0,
        };
        let (root, code) = run(&args(&["--help", "--format", "json"]), false, &mut auth);
        assert_eq!(code, 0);
        assert!(root.contains("recommendations"));
        assert!(root.contains("episode"));
        assert!(root.contains("transcript"));
        let (recent, code) = run(
            &args(&["history", "recent", "--help", "--format", "json"]),
            false,
            &mut auth,
        );
        assert_eq!(code, 0);
        assert!(!recent.contains("--cursor"));
        let (queue, code) = run(
            &args(&["queue", "--help", "--format", "json"]),
            false,
            &mut auth,
        );
        assert_eq!(code, 0);
        assert!(queue.contains("queue list"));
        let (inbox, code) = run(
            &args(&["inbox", "list", "--help", "--format", "json"]),
            false,
            &mut auth,
        );
        assert_eq!(code, 0);
        assert!(!inbox.contains("rank"));
        assert_eq!(auth.client_calls, 0);
    }

    #[test]
    fn approved_native_client_path_reads_empty_store_without_transport() {
        use std::sync::{
            Arc,
            atomic::{AtomicUsize, Ordering},
        };
        struct EmptyStore(Arc<AtomicUsize>);
        impl coordination::CredentialStore for EmptyStore {
            fn load(&self) -> Result<Option<(u64, Vec<u8>)>, ()> {
                self.0.fetch_add(1, Ordering::SeqCst);
                Ok(None)
            }
            fn save(&self, _: u64, _: &[u8]) -> Result<(), ()> {
                unreachable!()
            }
            fn delete(&self) -> Result<bool, ()> {
                unreachable!()
            }
        }
        struct Offline {
            dir: tempfile::TempDir,
            reads: Arc<AtomicUsize>,
            sends: Arc<AtomicUsize>,
        }
        impl AuthServices for Offline {
            fn login(&mut self, _: bool) -> Result<(), &'static str> {
                unreachable!()
            }
            fn status(&mut self) -> Result<(bool, bool), &'static str> {
                unreachable!()
            }
            fn logout(&mut self) -> Result<bool, &'static str> {
                unreachable!()
            }
            fn open_client(&mut self) -> Result<CliClient, &'static str> {
                let sends = self.sends.clone();
                let transport: CliTransport = Box::new(move |_, _, _, _| {
                    sends.fetch_add(1, Ordering::SeqCst);
                    Err("NETWORK_ERROR")
                });
                connect_account_client(
                    self.dir.path(),
                    Box::new(EmptyStore(self.reads.clone())),
                    transport,
                )
            }
        }
        let dir = tempfile::tempdir().unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        }
        let reads = Arc::new(AtomicUsize::new(0));
        let sends = Arc::new(AtomicUsize::new(0));
        let mut services = Offline {
            dir,
            reads: reads.clone(),
            sends: sends.clone(),
        };
        let (output, status) = run(&args(&["--format", "json"]), false, &mut services);
        assert_eq!(status, 0);
        assert_eq!(
            serde_json::from_str::<Value>(&output).unwrap()["status"],
            "not_logged_in"
        );
        assert_eq!(reads.load(Ordering::SeqCst), 1);
        assert_eq!(sends.load(Ordering::SeqCst), 0);
    }

    #[test]
    fn approved_home_without_session_uses_no_transport() {
        let mut auth = MemoryAuth {
            active: false,
            client_calls: 0,
            callback_calls: 0,
        };
        let (output, code) = run(&args(&["--format", "json"]), false, &mut auth);
        assert_eq!(code, 0);
        let value: Value = serde_json::from_str(&output).unwrap();
        assert_eq!(value["status"], "not_logged_in");
        let guidance = value["guidance"].as_str().unwrap();
        assert!(guidance.contains("Never pass credentials"));
        assert!(guidance.contains("xyz-axi queue list --help"));
        assert!(!guidance.contains("xyz-axi queue add --help"));
        assert!(guidance.contains("xyz-axi transcript --help"));
        assert_eq!(auth.client_calls, 1);
    }

    #[test]
    fn approved_stats_cli_compares_complete_formats_and_request_order() {
        use std::sync::{Arc, Mutex};
        #[derive(Clone)]
        struct Store(SharedSession);
        impl coordination::CredentialStore for Store {
            fn load(&self) -> Result<Option<(u64, Vec<u8>)>, ()> {
                Ok(self.0.lock().unwrap().clone())
            }
            fn save(&self, generation: u64, bytes: &[u8]) -> Result<(), ()> {
                *self.0.lock().unwrap() = Some((generation, bytes.to_vec()));
                Ok(())
            }
            fn delete(&self) -> Result<bool, ()> {
                Ok(self.0.lock().unwrap().take().is_some())
            }
        }
        struct Fixture {
            dir: tempfile::TempDir,
            store: Store,
            calls: Arc<Mutex<Vec<String>>>,
            fail_profile: bool,
            total_case: u8,
        }
        impl AuthServices for Fixture {
            fn login(&mut self, _: bool) -> Result<(), &'static str> {
                unreachable!()
            }
            fn status(&mut self) -> Result<(bool, bool), &'static str> {
                unreachable!()
            }
            fn logout(&mut self) -> Result<bool, &'static str> {
                unreachable!()
            }
            fn open_client(&mut self) -> Result<CliClient, &'static str> {
                let calls = self.calls.clone();
                let fail_profile = self.fail_profile;
                let total_case = self.total_case;
                let transport: CliTransport = Box::new(move |operation, query, _, _| {
                    calls.lock().unwrap().push(format!("{operation:?}"));
                    let body = match operation {
                        network::Operation::ProfileGet => {
                            if fail_profile {
                                return Err("NETWORK_ERROR");
                            }
                            if total_case == 3 {
                                return Ok(network::ApiResponse {
                                    status: 401,
                                    headers: reqwest::header::HeaderMap::new(),
                                    body: br#"{"code":401}"#.to_vec(),
                                });
                            }
                            json!({"data":{"uid":"user-a"}})
                        }
                        network::Operation::UserStatsGet => {
                            assert_eq!(query, Some("user-a"));
                            match total_case {
                                1 => json!({"data":{}}),
                                2 => json!({"data":{"totalPlayedSeconds":null}}),
                                _ => json!({"data":{"totalPlayedSeconds":0,"subscriptionCount":3}}),
                            }
                        }
                        network::Operation::PlaylistPull => {
                            json!({"data":{"list":[],"sha":"rev-1"}})
                        }
                        network::Operation::HistoryList if total_case == 4 => {
                            json!({"data":[{"episode":{"eid":"ep-a","title":"First episode","podcast":{"pid":"show-a","title":"A show"}}}]})
                        }
                        network::Operation::HistoryList => json!({"data":[]}),
                        network::Operation::PlaybackProgressList => {
                            json!({"data":[{"eid":"ep-a","pid":"show-a","progress":0,"playedAt":"2026-01-01T10:30:00Z"}]})
                        }
                        _ => panic!("unexpected request"),
                    };
                    Ok(network::ApiResponse {
                        status: 200,
                        headers: reqwest::header::HeaderMap::new(),
                        body: serde_json::to_vec(&body).unwrap(),
                    })
                });
                account::AccountClient::new(
                    self.dir.path(),
                    Box::new(self.store.clone()) as CliStore,
                    transport,
                )
            }
        }
        let dir = tempfile::tempdir().unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        }
        let store = Store(Arc::new(Mutex::new(None)));
        let session = json!({"accessToken":"fixture-access","refreshToken":"fixture-refresh","deviceId":"fixture-device"});
        coordination::commit(
            dir.path(),
            &store,
            0,
            false,
            &serde_json::to_vec(&session).unwrap(),
        )
        .unwrap();
        let calls = Arc::new(Mutex::new(Vec::new()));
        let mut auth = Fixture {
            dir,
            store,
            calls: calls.clone(),
            fail_profile: false,
            total_case: 0,
        };
        let (home_output, home_status) = home_with_read_only(Format::Json, &mut auth, true);
        assert_eq!(home_status, 0, "{home_output}");
        let home_value: Value = serde_json::from_str(&home_output).unwrap();
        for required in ["PlaylistPull", "HistoryList"] {
            assert!(calls.lock().unwrap().iter().any(|call| call == required));
        }
        assert_eq!(home_value["authenticated"], true);
        assert_eq!(home_value["queue_count"], 0);
        assert_eq!(home_value["total_played_seconds"], 0);
        assert_eq!(home_value["guidance"], current_guidance().unwrap());
        for forbidden in ["RefreshToken", "PlaylistPatch", "PlaybackProgressUpdate"] {
            assert!(!calls.lock().unwrap().iter().any(|call| call == forbidden));
        }
        calls.lock().unwrap().clear();
        let (output, status) = run(&args(&["stats", "--format", "json"]), false, &mut auth);
        assert_eq!(status, 0);
        let value: Value = serde_json::from_str(&output).unwrap();
        assert_eq!(
            value,
            json!({"source":"account", "total_played_seconds":0, "total_played_formatted":"0h 0m", "total_played_status":"present"})
        );
        let (toon, status) = run(&args(&["stats"]), false, &mut auth);
        assert_eq!(status, 0);
        assert_eq!(
            toon,
            "source: account\ntotal_played_formatted: 0h 0m\ntotal_played_seconds: 0\ntotal_played_status: present\n"
        );
        assert_eq!(
            *calls.lock().unwrap(),
            ["ProfileGet", "UserStatsGet", "ProfileGet", "UserStatsGet"]
        );
        auth.fail_profile = true;
        let (output, status) = run(&args(&["--format", "json"]), false, &mut auth);
        assert_eq!(status, 0);
        let home: Value = serde_json::from_str(&output).unwrap();
        assert_eq!(home["degraded"], true);
        assert_eq!(home["total_played_seconds"], Value::Null);
        assert_eq!(home["queue_count"], 0);
        assert_eq!(home["recent_history"], json!([]));
        auth.fail_profile = false;
        for case in [1, 2] {
            auth.total_case = case;
            let (output, status) = run(&args(&["--format", "json"]), false, &mut auth);
            assert_eq!(status, 0);
            let home: Value = serde_json::from_str(&output).unwrap();
            assert_eq!(home["degraded"], true);
            assert_eq!(home["total_played_seconds"], Value::Null);
        }
        calls.lock().unwrap().clear();
        auth.total_case = 4;
        let (output, status) = home_with_read_only(Format::Json, &mut auth, true);
        assert_eq!(status, 0, "{output}");
        let home: Value = serde_json::from_str(&output).unwrap();
        assert_eq!(home["recent_history"][0]["eid"], "ep-a");
        assert_eq!(
            calls
                .lock()
                .unwrap()
                .iter()
                .filter(|call| *call == "PlaybackProgressList")
                .count(),
            1
        );
        calls.lock().unwrap().clear();
        auth.total_case = 3;
        let (output, status) = home_with_read_only(Format::Json, &mut auth, true);
        for forbidden in ["RefreshToken", "PlaylistPatch", "PlaybackProgressUpdate"] {
            assert!(!calls.lock().unwrap().iter().any(|call| call == forbidden));
        }
        assert_eq!(status, 1, "{output}");
        assert_eq!(
            serde_json::from_str::<Value>(&output).unwrap()["code"],
            "AUTH_EXPIRED"
        );
    }

    #[test]
    fn approved_transcript_local_and_help_skip_account_client() {
        let dir = tempfile::tempdir().unwrap();
        let input = dir.path().join("transcript.json");
        std::fs::write(
            &input,
            br#"[{"startMs":0,"text":"And so, my fellow Americans:"}]"#,
        )
        .unwrap();
        let mut auth = MemoryAuth {
            active: false,
            client_calls: 0,
            callback_calls: 0,
        };
        let (output, status) = run(
            &args(&[
                "transcript",
                "view",
                "--input",
                input.to_str().unwrap(),
                "--format",
                "json",
            ]),
            false,
            &mut auth,
        );
        assert_eq!(status, 0);
        let value: Value = serde_json::from_str(&output).unwrap();
        assert_eq!(value["segments"][0]["text"], "And so, my fellow Americans:");
        let (_, status) = run(&args(&["transcript", "export", "--help"]), false, &mut auth);
        assert_eq!(status, 0);
        assert_eq!(auth.client_calls, 0);
    }

    #[test]
    fn approved_episode_routes_cli_to_authenticated_read() {
        use std::sync::{Arc, Mutex};
        #[derive(Clone)]
        struct Store(SharedSession);
        impl coordination::CredentialStore for Store {
            fn load(&self) -> Result<Option<(u64, Vec<u8>)>, ()> {
                Ok(self.0.lock().unwrap().clone())
            }
            fn save(&self, generation: u64, bytes: &[u8]) -> Result<(), ()> {
                *self.0.lock().unwrap() = Some((generation, bytes.to_vec()));
                Ok(())
            }
            fn delete(&self) -> Result<bool, ()> {
                Ok(self.0.lock().unwrap().take().is_some())
            }
        }
        struct EpisodeAuth {
            dir: tempfile::TempDir,
            store: Store,
            failure: u8,
        }
        impl AuthServices for EpisodeAuth {
            fn open_client(&mut self) -> Result<CliClient, &'static str> {
                let failure = self.failure;
                let send: CliTransport = Box::new(move |op, query, _, _| {
                    if failure == 1
                        || (failure == 2 && matches!(op, network::Operation::EpisodeTranscriptGet))
                    {
                        return Ok(network::ApiResponse { status: 200, headers: Default::default(), body: br#"{"code":500.0,"data":{"eid":"ep-100","transcriptMediaId":"media-123"}}"#.to_vec() });
                    }
                    if !matches!(op, network::Operation::EpisodeGet) || query != Some("ep-100") {
                        return Err("UNEXPECTED_REQUEST");
                    }
                    Ok(network::ApiResponse { status: 200, headers: Default::default(), body: serde_json::to_vec(&json!({"data":{"eid":"ep-100","title":"测试单集","description":"<p>本期节目</p>","transcriptMediaId":"media-123"}})).unwrap() })
                });
                account::AccountClient::new(
                    self.dir.path(),
                    Box::new(self.store.clone()) as CliStore,
                    send,
                )
            }
            fn login(&mut self, _: bool) -> Result<(), &'static str> {
                unreachable!()
            }
            fn status(&mut self) -> Result<(bool, bool), &'static str> {
                unreachable!()
            }
            fn logout(&mut self) -> Result<bool, &'static str> {
                unreachable!()
            }
        }
        let dir = tempfile::tempdir().unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        }
        let store = Store(Arc::new(Mutex::new(None)));
        let session = json!({"accessToken":"fixture-access","refreshToken":"fixture-refresh","deviceId":"fixture-device"});
        coordination::commit(
            dir.path(),
            &store,
            0,
            false,
            &serde_json::to_vec(&session).unwrap(),
        )
        .unwrap();
        let mut auth = EpisodeAuth {
            dir,
            store,
            failure: 0,
        };
        let (output, code) = run(
            &args(&["episode", "view", "ep-100", "--format", "json"]),
            false,
            &mut auth,
        );
        assert_eq!(code, 0);
        let value: Value = serde_json::from_str(&output).unwrap();
        assert_eq!(value["title"], "测试单集");
        assert_eq!(value["description"], "本期节目");
        assert_eq!(value["description_characters"], 4);
        assert!(value.get("help").is_none());
        auth.failure = 1;
        for command in [
            vec!["episode", "view", "ep-100"],
            vec!["episode", "comments", "ep-100"],
            vec!["transcript", "view", "--eid", "ep-100"],
        ] {
            let (output, code) = run(&args(&command), false, &mut auth);
            assert_eq!(code, 1);
            assert!(output.contains("REQUEST_FAILED"));
        }
        auth.failure = 2;
        let (output, code) = run(
            &args(&["transcript", "view", "--eid", "ep-100"]),
            false,
            &mut auth,
        );
        assert_eq!(code, 1);
        assert!(output.contains("REQUEST_FAILED"));
    }

    #[test]
    fn replacement_and_logout_are_structured() {
        let mut auth = MemoryAuth {
            active: true,
            client_calls: 0,
            callback_calls: 0,
        };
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
