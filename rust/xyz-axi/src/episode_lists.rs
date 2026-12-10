use crate::{
    account::AccountClient,
    account_reads::json_response,
    coordination::CredentialStore,
    cursor,
    network::{ApiResponse, Operation},
};
use reqwest::header::HeaderMap;
use serde_json::{Value, json};

pub const DEFAULT_FIELDS: &[&str] = &["eid", "title", "podcast_title", "pub_date"];
pub const ALLOWED_FIELDS: &[&str] = &[
    "eid",
    "title",
    "podcast_title",
    "pub_date",
    "duration_seconds",
    "pid",
    "description",
    "rank",
];

fn row(
    episode: &Value,
    fields: &[&str],
    rank: Option<usize>,
) -> Result<(Value, Option<String>), &'static str> {
    let obj = episode.as_object().ok_or("INVALID_RESPONSE")?;
    for key in ["eid", "pid", "title", "pubDate", "description"] {
        if obj.get(key).is_some_and(|v| !v.is_null() && !v.is_string()) {
            return Err("INVALID_RESPONSE");
        }
    }
    let podcast = obj
        .get("podcast")
        .filter(|v| !v.is_null())
        .map(|v| v.as_object().ok_or("INVALID_RESPONSE"))
        .transpose()?;
    let nested = podcast.and_then(|v| v.get("pid")).and_then(Value::as_str);
    let direct = obj.get("pid").and_then(Value::as_str);
    if nested.is_some() && direct.is_some() && nested != direct {
        return Err("INVALID_RESPONSE");
    }
    let raw = obj.get("description").and_then(Value::as_str);
    let chars = raw.map(|s| s.chars().count()).unwrap_or(0);
    let preview =
        raw.map(|s| crate::sanitize::plain_text(&s.chars().take(1000).collect::<String>()));
    let eid = obj.get("eid").and_then(Value::as_str);
    let mut selected = serde_json::Map::new();
    for field in fields {
        let value = match *field {
            "eid" => json!(eid),
            "pid" => json!(direct.or(nested)),
            "title" => json!(
                obj.get("title")
                    .and_then(Value::as_str)
                    .map(crate::sanitize::plain_text)
            ),
            "podcast_title" => json!(
                podcast
                    .and_then(|p| p.get("title"))
                    .and_then(Value::as_str)
                    .map(crate::sanitize::plain_text)
            ),
            "pub_date" => json!(obj.get("pubDate").and_then(Value::as_str)),
            "duration_seconds" => json!(
                obj.get("duration")
                    .and_then(Value::as_i64)
                    .filter(|n| *n >= 0)
            ),
            "description" => json!(preview),
            "rank" => json!(rank),
            _ => return Err("INVALID_FIELDS"),
        };
        selected.insert((*field).to_owned(), value);
    }
    let notice = if fields.contains(&"description") && chars > 1000 {
        selected.insert("description_total_characters".into(), json!(chars));
        eid.filter(|id| Operation::EpisodeGet.url(Some(id)).is_ok())
            .map(|id| format!("xyz-axi episode view {id} --full"))
    } else {
        None
    };
    Ok((Value::Object(selected), notice))
}

pub fn inbox<S, T>(
    client: &AccountClient<S, T>,
    limit: usize,
    input: Option<&str>,
    fields: &[&str],
) -> Result<Value, &'static str>
where
    S: CredentialStore,
    T: Fn(Operation, Option<&str>, HeaderMap, Option<Vec<u8>>) -> Result<ApiResponse, &'static str>
        + Send
        + Sync,
{
    if !(1..=100).contains(&limit) {
        return Err("INVALID_LIMIT");
    }
    let initial = input.map(cursor::decode).transpose()?;
    let mut payload = json!({"limit":limit});
    if let Some(value) = &initial {
        payload["loadMoreKey"] = value.clone();
    }
    let response = client.request_checked(
        Operation::InboxList,
        None,
        Some(serde_json::to_vec(&payload).map_err(|_| "INVALID_REQUEST")?),
    )?;
    let root = json_response(response)?;
    let data = root.get("data").ok_or("INVALID_RESPONSE")?;
    let (entries, next) = if let Some(entries) = data.as_array() {
        (entries, root.get("loadMoreKey"))
    } else if root.get("loadMoreKey").is_none() {
        (
            data.get("data")
                .and_then(Value::as_array)
                .ok_or("INVALID_RESPONSE")?,
            data.get("loadMoreKey"),
        )
    } else {
        return Err("INVALID_RESPONSE");
    };
    let next = next.filter(|v| !v.is_null() && !v.as_str().is_some_and(|s| s.trim().is_empty()));
    let repeated = next.is_some() && next == initial.as_ref();
    let next = if repeated {
        None
    } else {
        next.map(cursor::encode).transpose()?
    };
    let mut notices = Vec::new();
    let rows = entries
        .iter()
        .map(|entry| {
            let (item, notice) = row(entry, fields, None)?;
            if let Some(notice) = notice {
                notices.push(notice);
            }
            Ok(item)
        })
        .collect::<Result<Vec<_>, &'static str>>()?;
    if let Some(token) = &next {
        notices.push(format!("xyz-axi inbox list --cursor {token}"));
    }
    if rows.is_empty() {
        notices.push("No subscription updates found".into());
    }
    if repeated {
        notices.push("Pagination stopped because the cursor repeated".into());
    }
    Ok(
        json!({"source":"inbox","requested_limit":limit,"returned":rows.len(),"empty":rows.is_empty(),"has_more":next.is_some(),"next_cursor":next,"stop_reason":if repeated { "cursor_loop" } else if next.is_some() { "more_available" } else { "complete" },"rows":rows,"help":notices}),
    )
}

pub fn recommendations<S, T>(
    client: &AccountClient<S, T>,
    kind: &str,
    initial: Option<&str>,
    budget: usize,
    fields: &[&str],
) -> Result<Value, &'static str>
where
    S: CredentialStore,
    T: Fn(Operation, Option<&str>, HeaderMap, Option<Vec<u8>>) -> Result<ApiResponse, &'static str>
        + Send
        + Sync,
{
    let category = match kind {
        "hot" => Some("HOT_EPISODES_IN_24_HOURS"),
        "trending" => Some("SKYROCKET_EPISODES"),
        "new" => Some("NEW_STAR_EPISODES"),
        "editor" | "for-you" => None,
        _ => return Err("INVALID_KIND"),
    };
    if !(1..=8).contains(&budget) || (category.is_some() && initial.is_some()) {
        return Err("INVALID_PAGE_BUDGET");
    }
    let initial = initial.map(cursor::decode).transpose()?;
    let mut episodes: Vec<Value> = Vec::new();
    let (pages, stop, next) = if let Some(category) = category {
        let root =
            json_response(client.request_checked(Operation::TopListGet, Some(category), None)?)?;
        let data = root
            .get("data")
            .and_then(Value::as_object)
            .ok_or("INVALID_RESPONSE")?;
        if data.get("category").and_then(Value::as_str) != Some(category)
            || data.get("targetType").and_then(Value::as_str) != Some("EPISODE")
        {
            return Err("INVALID_RESPONSE");
        }
        let items = data
            .get("items")
            .and_then(Value::as_array)
            .ok_or("INVALID_RESPONSE")?;
        for item in items {
            if let Some(episode) = item.get("item").filter(|v| v.is_object()) {
                episodes.push(episode.clone());
            }
        }
        (1, "complete", None)
    } else {
        let result = crate::pagination::collect(initial, budget, |cursor| {
            let mut payload = if kind == "for-you" {
                json!({"returnAll":false})
            } else {
                json!({})
            };
            if let Some(cursor) = cursor {
                payload["loadMoreKey"] = cursor.clone();
            }
            let operation = if kind == "editor" {
                Operation::EditorPickList
            } else {
                Operation::DiscoveryFeedList
            };
            json_response(client.request_checked(
                operation,
                None,
                Some(serde_json::to_vec(&payload).map_err(|_| "INVALID_REQUEST")?),
            )?)
        })?;
        for entry in &result.entries {
            if kind == "editor" {
                let picks = entry
                    .get("picks")
                    .and_then(Value::as_array)
                    .ok_or("INVALID_RESPONSE")?;
                for pick in picks {
                    if let Some(episode) = pick.get("episode").filter(|v| v.is_object()) {
                        episodes.push(episode.clone());
                    }
                }
            } else {
                match entry.get("type").and_then(Value::as_str) {
                    Some("PRESET_CONTENT") => {
                        if let Some(contents) =
                            entry.pointer("/data/contents").and_then(Value::as_array)
                        {
                            for item in contents {
                                if let Some(ep) = item.get("episode").filter(|v| v.is_object()) {
                                    episodes.push(ep.clone());
                                }
                            }
                        }
                    }
                    Some("DISCOVERY_PICK") => {
                        if let Some(ep) = entry.pointer("/data/episode").filter(|v| v.is_object()) {
                            episodes.push(ep.clone());
                        } else if let Some(items) = entry.get("data").and_then(Value::as_array) {
                            for item in items {
                                episodes.push(item.get("episode").unwrap_or(item).clone());
                            }
                        }
                    }
                    Some("DISCOVERY_COLLECTION") => {
                        if let Some(items) = entry.get("data").and_then(Value::as_array) {
                            for item in items {
                                if item.get("targetType").and_then(Value::as_str) == Some("EPISODE")
                                {
                                    if let Some(target) = item.get("target") {
                                        if let Some(items) = target.as_array() {
                                            for item in items {
                                                episodes.push(
                                                    item.get("episode").unwrap_or(item).clone(),
                                                );
                                            }
                                        } else {
                                            episodes.push(
                                                target.get("episode").unwrap_or(target).clone(),
                                            );
                                        }
                                    }
                                }
                            }
                        }
                    }
                    _ => {}
                }
            }
        }
        (
            result.pages,
            result.stop,
            result.next.map(|next| cursor::encode(&next)).transpose()?,
        )
    };
    let mut notices = Vec::new();
    let mut rows = Vec::new();
    for episode in episodes {
        if episode
            .get("eid")
            .and_then(Value::as_str)
            .is_none_or(str::is_empty)
            || episode.get("title").and_then(Value::as_str).is_none()
        {
            continue;
        }
        let (value, notice) = row(&episode, fields, category.map(|_| rows.len() + 1))?;
        if let Some(notice) = notice {
            notices.push(notice);
        }
        rows.push(value);
    }
    if let Some(token) = &next {
        notices.push(format!(
            "xyz-axi recommendations list --kind {kind} --cursor {token}"
        ));
    }
    if rows.is_empty() {
        notices.push("No recommendations found".into());
    }
    if stop == "cursor_loop" {
        notices.push("Pagination stopped because the cursor repeated".into());
    }
    Ok(
        json!({"source":"recommendations", "kind":kind, "pages_fetched":pages, "stop_reason":stop, "next_cursor":next, "returned":rows.len(), "rows":rows, "help":notices}),
    )
}
