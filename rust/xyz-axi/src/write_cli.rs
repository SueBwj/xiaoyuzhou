use crate::{
    Format, error, network, render,
    writes::{self, Transport},
};
use serde_json::json;

pub enum Command<'a> {
    Queue { action: &'a str, eid: &'a str },
    Progress { eid: &'a str, seconds: u64 },
}

pub fn parse<'a>(args: &[&'a str]) -> Result<Command<'a>, &'static str> {
    match args {
        ["queue", action @ ("add" | "remove"), eid] if network::valid_episode_id(eid) => {
            Ok(Command::Queue { action, eid })
        }
        ["progress", "set", tail @ ..] => {
            let (eid, seconds) = writes::parse_progress(tail)?;
            Ok(Command::Progress { eid, seconds })
        }
        _ => Err("VALIDATION_ERROR"),
    }
}

pub fn execute<T: Transport>(
    command: Command<'_>,
    transport: &mut T,
    format: Format,
    now: &str,
) -> (String, u8) {
    let outcome = match command {
        Command::Queue { action, eid } => writes::queue(transport, action, eid),
        Command::Progress { eid, seconds } => writes::progress(transport, eid, seconds, now),
    };
    match outcome {
        Ok(value) => (render(&value, format), 0),
        Err(code) => error(
            "The requested update could not be confirmed".into(),
            match code {
                "NOT_LOGGED_IN" => "Run xyz-axi auth login before attempting an update",
                "AUTH_EXPIRED" | "REFRESH_FAILED" => {
                    "Run xyz-axi auth status; if the session is unavailable, run xyz-axi auth login"
                }
                "CHALLENGE_REQUIRED" => {
                    "Complete verification in the official app and check xyz-axi auth status"
                }
                "FORBIDDEN" => {
                    "Check account access in the official app and run xyz-axi auth status"
                }
                "PLAYLIST_CONFLICT" => "Run xyz-axi queue list to inspect the current queue",
                _ => "Inspect the current account state; the update outcome may be unknown",
            },
            format,
            code,
            1,
        ),
    }
}

pub fn help(group: &str, subcommand: &str) -> serde_json::Value {
    match (group, subcommand) {
        ("queue", "add") => {
            json!({"usage":"xyz-axi queue add <eid> [--format toon|json]", "description":"Add an episode to the playback queue"})
        }
        ("queue", "remove") => {
            json!({"usage":"xyz-axi queue remove <eid> [--format toon|json]", "description":"Remove an episode from the playback queue"})
        }
        _ => {
            json!({"usage":"xyz-axi progress set <eid> --seconds <N> [--format toon|json]", "description":"Set the playback position in seconds"})
        }
    }
}
