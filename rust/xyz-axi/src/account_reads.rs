use crate::{
    account::AccountClient,
    coordination::CredentialStore,
    network::{ApiResponse, Operation},
};
use reqwest::header::HeaderMap;
use serde_json::Value;

pub fn json_response(response: ApiResponse) -> Result<Value, &'static str> {
    if !(200..300).contains(&response.status) {
        return Err("REQUEST_FAILED");
    }
    let value: Value = serde_json::from_slice(&response.body).map_err(|_| "INVALID_RESPONSE")?;
    if !value.is_object() {
        return Err("INVALID_RESPONSE");
    }
    if value.get("success").and_then(Value::as_bool) == Some(false)
        || value
            .get("code")
            .and_then(Value::as_f64)
            .is_some_and(|code| code != 0.0 && code != 200.0)
    {
        return Err("REQUEST_FAILED");
    }
    Ok(value)
}

pub struct QueuePage {
    pub ids: Vec<String>,
    pub has_more: bool,
    pub revision_changed: bool,
}

pub fn queue<S, T>(
    client: &AccountClient<S, T>,
    max_pages: usize,
) -> Result<QueuePage, &'static str>
where
    S: CredentialStore,
    T: Fn(Operation, Option<&str>, HeaderMap, Option<Vec<u8>>) -> Result<ApiResponse, &'static str>
        + Send
        + Sync,
{
    if !(1..=5).contains(&max_pages) {
        return Err("INVALID_PAGE_BUDGET");
    }
    let mut ids = Vec::new();
    let mut seen = std::collections::HashSet::new();
    let mut seen_cursors = Vec::new();
    let mut cursor: Option<Value> = None;
    let mut revision: Option<String> = None;
    let mut revision_changed = false;
    for page in 1..=max_pages {
        let payload = match &cursor {
            Some(cursor) => serde_json::json!({"loadMoreKey":cursor}),
            None => serde_json::json!({}),
        };
        let bytes = serde_json::to_vec(&payload).map_err(|_| "INVALID_REQUEST")?;
        let root =
            json_response(client.request_checked(Operation::PlaylistPull, None, Some(bytes))?)?;
        let data = root
            .get("data")
            .and_then(Value::as_object)
            .ok_or("INVALID_RESPONSE")?;
        let list = data
            .get("list")
            .and_then(Value::as_array)
            .ok_or("INVALID_RESPONSE")?;
        if let Some(sha) = data.get("sha").filter(|v| !v.is_null()) {
            let sha = sha
                .as_str()
                .map(str::trim)
                .filter(|v| !v.is_empty())
                .ok_or("INVALID_RESPONSE")?;
            if let Some(old) = &revision {
                revision_changed |= old != sha;
            } else {
                revision = Some(sha.to_owned());
            }
        }
        for entry in list {
            let id = entry
                .as_str()
                .map(str::trim)
                .filter(|id| !id.is_empty())
                .ok_or("INVALID_RESPONSE")?;
            if seen.insert(id.to_owned()) {
                ids.push(id.to_owned());
            }
        }
        let next = root
            .get("loadMoreKey")
            .filter(|v| !v.is_null() && *v != &Value::String(String::new()))
            .cloned();
        if next.is_some() && list.is_empty() {
            return Err("INVALID_CURSOR");
        }
        let Some(next) = next else {
            return Ok(QueuePage {
                ids,
                has_more: false,
                revision_changed,
            });
        };
        if seen_cursors.contains(&next) {
            return Err("INVALID_CURSOR");
        }
        if page == max_pages {
            return Ok(QueuePage {
                ids,
                has_more: true,
                revision_changed,
            });
        }
        seen_cursors.push(next.clone());
        cursor = Some(next);
    }
    unreachable!()
}

pub fn stats<S, T>(client: &AccountClient<S, T>) -> Result<(Value, u8), &'static str>
where
    S: CredentialStore,
    T: Fn(Operation, Option<&str>, HeaderMap, Option<Vec<u8>>) -> Result<ApiResponse, &'static str>
        + Send
        + Sync,
{
    let profile = json_response(client.request_checked(Operation::ProfileGet, None, None)?)?;
    let uid = profile
        .pointer("/data/uid")
        .or_else(|| profile.pointer("/data/user/uid"))
        .or_else(|| profile.get("uid"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|uid| !uid.is_empty())
        .ok_or("INVALID_RESPONSE")?;
    let response =
        json_response(client.request_checked(Operation::UserStatsGet, Some(uid), None)?)?;
    crate::stats::snapshot(&response)
}
