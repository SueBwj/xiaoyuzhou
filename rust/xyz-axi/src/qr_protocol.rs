use crate::network::ApiResponse;
use serde_json::Value;
use std::time::Duration;

pub struct Ticket {
    pub id: String,
    pub url: String,
    pub ttl: Duration,
    pub interval: Duration,
}

pub enum Poll {
    Waiting,
    Confirmed { access: String, refresh: String },
    Expired,
    Cancelled,
    Used,
}

fn json_response(response: &ApiResponse) -> Result<Value, &'static str> {
    if response.status == 429 {
        return Err("RATE_LIMITED");
    }
    let value: Value = serde_json::from_slice(&response.body).unwrap_or(Value::Null);
    if let Some(reason) = crate::network::blocked(response) {
        return Err(reason);
    }
    if !(200..300).contains(&response.status) {
        return Err("AUTH_FAILED");
    }
    if !value.is_object() || value.get("success").and_then(Value::as_bool) == Some(false) {
        return Err("INVALID_RESPONSE");
    }
    Ok(value)
}

fn nonempty(value: Option<&str>) -> Option<&str> {
    value.map(str::trim).filter(|s| !s.is_empty())
}

pub fn ticket(response: &ApiResponse) -> Result<Ticket, &'static str> {
    let root = json_response(response)?;
    let data = root.get("data").filter(|v| v.is_object()).unwrap_or(&root);
    let id = nonempty(
        data.get("id")
            .or_else(|| data.get("sessionId"))
            .and_then(Value::as_str),
    )
    .ok_or("INVALID_TICKET")?;
    if id.len() > 128
        || !id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
    {
        return Err("INVALID_TICKET");
    }
    let fallback = format!("https://h5.xiaoyuzhoufm.com/oauth?qrcode_id={id}");
    let raw = nonempty(
        data.get("url")
            .or_else(|| data.get("qrUrl"))
            .and_then(Value::as_str),
    )
    .unwrap_or(&fallback);
    let parsed = url::Url::parse(raw).map_err(|_| "INVALID_TICKET")?;
    if parsed.scheme() != "https"
        || parsed.host_str().is_none()
        || !parsed.username().is_empty()
        || parsed.password().is_some()
    {
        return Err("INVALID_TICKET");
    }
    let ttl = match data
        .get("expiresInSeconds")
        .or_else(|| data.get("expiresIn"))
    {
        Some(value) => value.as_u64().ok_or("INVALID_TICKET")?,
        None => 120,
    }
    .min(120);
    let interval = match data.get("pollIntervalSeconds") {
        Some(value) => value.as_u64().ok_or("INVALID_TICKET")?,
        None => 2,
    }
    .min(10);
    if ttl == 0 || interval == 0 {
        return Err("INVALID_TICKET");
    }
    Ok(Ticket {
        id: id.into(),
        url: parsed.to_string(),
        ttl: Duration::from_secs(ttl),
        interval: Duration::from_secs(interval),
    })
}

pub fn poll(response: &ApiResponse, ticket_id: &str) -> Result<Poll, &'static str> {
    if let Some(reason) = crate::network::blocked(response) {
        return Err(reason);
    }
    if matches!(response.status, 400 | 401) {
        return Ok(Poll::Expired);
    }
    let root = json_response(response)?;
    let data = root.get("data").filter(|v| v.is_object()).unwrap_or(&root);
    let id = nonempty(
        data.get("id")
            .or_else(|| data.get("sessionId"))
            .and_then(Value::as_str),
    )
    .unwrap_or(ticket_id);
    if id != ticket_id {
        return Err("STALE_TICKET");
    }
    match data
        .get("status")
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim()
        .to_ascii_uppercase()
        .as_str()
    {
        "WAITING" | "WAITTING" | "SCANNED" => Ok(Poll::Waiting),
        "EXPIRED" => Ok(Poll::Expired),
        "CANCELLED" | "CANCELED" => Ok(Poll::Cancelled),
        "USED" | "CONFIRMED" => match crate::tokens::pair(&response.headers, &root) {
            Ok((access, refresh)) => Ok(Poll::Confirmed { access, refresh }),
            Err(())
                if data
                    .get("status")
                    .and_then(Value::as_str)
                    .is_some_and(|s| s.trim().eq_ignore_ascii_case("USED"))
                    && !crate::tokens::has_candidates(&response.headers, &root) =>
            {
                Ok(Poll::Used)
            }
            Err(()) => Err("INVALID_SESSION"),
        },
        _ => Err("INVALID_RESPONSE"),
    }
}
