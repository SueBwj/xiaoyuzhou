use crate::network::Operation;
use serde_json::{Value, json};
use std::collections::HashSet;

pub struct Response {
    pub status: u16,
    pub body: Value,
}

pub trait Transport {
    fn request(
        &mut self,
        operation: Operation,
        query: Option<&str>,
        body: Option<Value>,
    ) -> Result<Response, &'static str>;
}

fn checked(response: Response) -> Result<Value, &'static str> {
    if response.status == 401 {
        return Err("AUTH_EXPIRED");
    }
    if !response.body.is_object() {
        return Err("INVALID_RESPONSE");
    }
    if !(200..300).contains(&response.status)
        || response.body.get("success").and_then(Value::as_bool) == Some(false)
        || response
            .body
            .get("code")
            .and_then(Value::as_i64)
            .is_some_and(|n| n != 0 && n != 200)
    {
        return Err("REQUEST_FAILED");
    }
    Ok(response.body)
}

fn valid_eid(eid: &str) -> bool {
    !eid.is_empty()
        && eid.len() <= 128
        && eid
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

pub fn parse_progress<'a>(args: &[&'a str]) -> Result<(&'a str, u64), &'static str> {
    if args.len() != 3
        || args[1] != "--seconds"
        || !valid_eid(args[0])
        || args[2].is_empty()
        || !args[2].bytes().all(|c| c.is_ascii_digit())
    {
        return Err("VALIDATION_ERROR");
    }
    let seconds = args[2].parse::<i64>().map_err(|_| "VALIDATION_ERROR")?;
    Ok((args[0], seconds as u64))
}

struct Queue {
    items: Vec<String>,
    sha: String,
    drifted: bool,
}

fn pull<T: Transport>(transport: &mut T) -> Result<Queue, &'static str> {
    let mut items = Vec::new();
    let mut sha: Option<String> = None;
    let mut drifted = false;
    let mut cursor: Option<Value> = None;
    let mut seen = Vec::new();
    for _ in 0..20 {
        let payload = cursor
            .as_ref()
            .map_or_else(|| json!({}), |c| json!({"loadMoreKey": c}));
        let root = checked(transport.request(Operation::PlaylistPull, None, Some(payload))?)?;
        let data = root
            .get("data")
            .and_then(Value::as_object)
            .ok_or("INVALID_RESPONSE")?;
        if let Some(value) = data.get("sha").filter(|v| !v.is_null()) {
            let page_sha = value
                .as_str()
                .map(str::trim)
                .filter(|v| !v.is_empty())
                .ok_or("INVALID_RESPONSE")?;
            if let Some(current) = &sha {
                drifted |= current != page_sha;
            } else {
                sha = Some(page_sha.to_owned());
            }
        }
        let list = data
            .get("list")
            .and_then(Value::as_array)
            .ok_or("INVALID_RESPONSE")?;
        for item in list {
            let id = item
                .as_str()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or("INVALID_RESPONSE")?;
            items.push(id.to_owned());
        }
        cursor = root
            .get("loadMoreKey")
            .filter(|c| !c.is_null() && c.as_str() != Some(""))
            .cloned();
        match &cursor {
            None => {
                return Ok(Queue {
                    items,
                    sha: sha.ok_or("INVALID_RESPONSE")?,
                    drifted,
                });
            }
            Some(c) if list.is_empty() || seen.contains(c) => return Err("CURSOR_ANOMALY"),
            Some(c) => seen.push(c.clone()),
        }
    }
    Err("CURSOR_ANOMALY")
}

pub fn queue<T: Transport>(
    transport: &mut T,
    action: &str,
    eid: &str,
) -> Result<Value, &'static str> {
    if !valid_eid(eid) || !matches!(action, "add" | "remove") {
        return Err("VALIDATION_ERROR");
    }
    let want = action == "add";
    for attempt in 1..=3 {
        let current = pull(transport)?;
        if current.drifted {
            continue;
        }
        if current.items.iter().any(|x| x == eid) == want {
            let count = current.items.iter().collect::<HashSet<_>>().len();
            return Ok(
                json!({"action":action,"eid":eid,"status":"noop","in_queue":want,"changed":false,"queue_count":count,"sha":current.sha}),
            );
        }
        let ops = if want {
            vec![json!({"action":"add","item":eid,"pos":0})]
        } else {
            current
                .items
                .iter()
                .enumerate()
                .rev()
                .filter(|(_, item)| *item == eid)
                .map(|(pos, _)| json!({"action":"rem","item":eid,"pos":pos}))
                .collect()
        };
        let id = uuid::Uuid::new_v4().to_string().to_uppercase();
        let response = transport.request(
            Operation::PlaylistPatch,
            None,
            Some(json!({"id":id,"base":current.sha,"ops":ops})),
        )?;
        if response.status == 409 {
            continue;
        }
        let root = checked(response)?;
        let data = root
            .get("data")
            .and_then(Value::as_object)
            .ok_or("INVALID_RESPONSE")?;
        match data.get("kind").and_then(Value::as_str) {
            Some("FIX" | "REJECT") => continue,
            Some("ACK")
                if data.get("id").and_then(Value::as_str).map(str::trim) == Some(id.as_str())
                    && data
                        .get("sha")
                        .and_then(Value::as_str)
                        .is_some_and(|s| !s.trim().is_empty()) => {}
            _ => return Err("INVALID_RESPONSE"),
        }
        let confirmed = pull(transport)?;
        if confirmed.drifted || confirmed.items.iter().any(|x| x == eid) != want {
            return Err("MUTATION_UNCONFIRMED");
        }
        let count = confirmed.items.iter().collect::<HashSet<_>>().len();
        return Ok(
            json!({"action":action,"eid":eid,"status":if want {"added"} else {"removed"},"in_queue":want,"changed":true,"verified":true,"attempts":attempt,"queue_count":count,"sha":confirmed.sha}),
        );
    }
    Err("PLAYLIST_CONFLICT")
}

pub fn progress<T: Transport>(
    transport: &mut T,
    eid: &str,
    seconds: u64,
    played_at: &str,
) -> Result<Value, &'static str> {
    if !valid_eid(eid)
        || seconds > i64::MAX as u64
        || chrono::DateTime::parse_from_rfc3339(played_at).is_err()
    {
        return Err("VALIDATION_ERROR");
    }
    let root = checked(transport.request(Operation::EpisodeGet, Some(eid), None)?)?;
    let data = root
        .get("data")
        .and_then(Value::as_object)
        .ok_or("INVALID_RESPONSE")?;
    if data.get("eid").and_then(Value::as_str).map(str::trim) != Some(eid) {
        return Err("INVALID_RESPONSE");
    }
    let direct = data.get("pid").filter(|v| !v.is_null());
    let nested = data
        .get("podcast")
        .and_then(Value::as_object)
        .and_then(|p| p.get("pid"))
        .filter(|v| !v.is_null());
    let parse_pid = |v: &Value| {
        v.as_str()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned)
            .ok_or("INVALID_RESPONSE")
    };
    let direct = direct.map(parse_pid).transpose()?;
    let nested = nested.map(parse_pid).transpose()?;
    if direct.is_some() && nested.is_some() && direct != nested {
        return Err("INVALID_RESPONSE");
    }
    let pid = direct.or(nested).ok_or("INVALID_RESPONSE")?;
    let duration = match data.get("duration") {
        None | Some(Value::Null) => Value::Null,
        Some(v) if v.as_u64().is_some_and(|n| n <= i64::MAX as u64) => v.clone(),
        _ => return Err("INVALID_RESPONSE"),
    };
    checked(transport.request(
        Operation::PlaybackProgressUpdate,
        None,
        Some(json!({"data":[{"pid":pid,"eid":eid,"progress":seconds,"playedAt":played_at}]})),
    )?)?;
    Ok(
        json!({"action":"set","eid":eid,"status":"updated","progress_seconds":seconds,"played_at":played_at,"duration_seconds":duration}),
    )
}
