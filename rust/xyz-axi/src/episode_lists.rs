use crate::{
    account::AccountClient,
    coordination::CredentialStore,
    cursor,
    network::{ApiResponse, Operation},
};
use reqwest::header::HeaderMap;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::num::NonZeroUsize;
use unicode_segmentation::UnicodeSegmentation;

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
    strict: bool,
) -> Result<(Value, Option<String>), &'static str> {
    let obj = episode.as_object().ok_or("INVALID_RESPONSE")?;
    for key in if strict {
        &["eid", "pid", "title", "pubDate", "description"][..]
    } else {
        &["eid", "title"][..]
    } {
        if obj
            .get(*key)
            .is_some_and(|v| !v.is_null() && !v.is_string())
        {
            return Err("INVALID_RESPONSE");
        }
    }
    let podcast_value = obj.get("podcast").filter(|v| !v.is_null());
    if strict && podcast_value.is_some_and(|v| !v.is_object()) {
        return Err("INVALID_RESPONSE");
    }
    let podcast = podcast_value.and_then(Value::as_object);
    if strict
        && podcast.is_some_and(|p| {
            ["pid", "title"]
                .iter()
                .any(|key| p.get(*key).is_some_and(|v| !v.is_null() && !v.is_string()))
        })
    {
        return Err("INVALID_RESPONSE");
    }
    if strict
        && obj
            .get("duration")
            .is_some_and(|v| !v.is_null() && crate::stats::non_negative_integer(v).is_none())
    {
        return Err("INVALID_RESPONSE");
    }
    fn nonempty(value: &Value) -> Option<&str> {
        value.as_str().map(str::trim).filter(|s| !s.is_empty())
    }
    let nested = podcast.and_then(|v| v.get("pid")).and_then(nonempty);
    let direct = obj.get("pid").and_then(nonempty);
    if strict && nested.is_some() && direct.is_some() && nested != direct {
        return Err("INVALID_RESPONSE");
    }
    let raw = obj.get("description").and_then(Value::as_str);
    let chars = raw.map(|s| s.graphemes(true).count()).unwrap_or(0);
    let preview =
        raw.map(|s| crate::sanitize::plain_text(&s.graphemes(true).take(1000).collect::<String>()));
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
                    .and_then(crate::stats::non_negative_integer)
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

const INBOX_CURSOR_PREFIX: &str = "inbox1:";

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct InboxContinuation {
    upstream: Option<Value>,
    request_limit: NonZeroUsize,
    consumed: NonZeroUsize,
    prefix_digest: [u8; 32],
}

enum InboxCursor {
    Service(Value),
    Continuation(InboxContinuation),
}

impl InboxCursor {
    fn decode(token: &str) -> Result<Self, &'static str> {
        let Some(token) = token.strip_prefix(INBOX_CURSOR_PREFIX) else {
            return cursor::decode(token).map(Self::Service);
        };
        let continuation: InboxContinuation =
            serde_json::from_value(cursor::decode(token)?).map_err(|_| "INVALID_CURSOR")?;
        if continuation.request_limit.get() > 100 {
            return Err("INVALID_CURSOR");
        }
        Ok(Self::Continuation(continuation))
    }
}

pub fn valid_inbox_cursor(token: &str) -> bool {
    InboxCursor::decode(token).is_ok()
}

fn inbox_prefix_digest(entries: &[Value]) -> Result<[u8; 32], &'static str> {
    // Match the displayed episode order even if mutable metadata changes between reads.
    let identities: Vec<_> = entries
        .iter()
        .map(|entry| {
            entry
                .get("eid")
                .filter(|value| value.as_str().is_some_and(|eid| !eid.is_empty()))
                .unwrap_or(entry)
        })
        .collect();
    let bytes = serde_json::to_vec(&identities).map_err(|_| "INVALID_RESPONSE")?;
    Ok(Sha256::digest(bytes).into())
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
    let initial = input.map(InboxCursor::decode).transpose()?;
    let (upstream, continuation) = match initial {
        None => (None, None),
        Some(InboxCursor::Service(ref upstream)) => (Some(upstream), None),
        Some(InboxCursor::Continuation(ref continuation)) => {
            (continuation.upstream.as_ref(), Some(continuation))
        }
    };
    let request_limit = continuation
        .map(|cursor| cursor.request_limit.get())
        .unwrap_or(limit);
    let mut payload = json!({"limit":request_limit});
    if let Some(value) = upstream {
        payload["loadMoreKey"] = value.clone();
    }
    let root = client.request_json(
        Operation::InboxList,
        None,
        Some(serde_json::to_vec(&payload).map_err(|_| "INVALID_REQUEST")?),
    )?;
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
    let start = if let Some(continuation) = continuation {
        let start = continuation.consumed.get();
        if start >= entries.len()
            || inbox_prefix_digest(&entries[..start])? != continuation.prefix_digest
        {
            return Err("INBOX_PAGE_CHANGED");
        }
        start
    } else {
        0
    };
    let end = (start + limit).min(entries.len());
    let next = next.filter(|v| !v.is_null() && !v.as_str().is_some_and(|s| s.trim().is_empty()));
    let repeated = end == entries.len() && next.is_some() && next == upstream;
    let next = if end < entries.len() {
        let continuation = InboxContinuation {
            upstream: upstream.cloned(),
            request_limit: NonZeroUsize::new(request_limit).ok_or("INVALID_CURSOR")?,
            consumed: NonZeroUsize::new(end).ok_or("INVALID_CURSOR")?,
            prefix_digest: inbox_prefix_digest(&entries[..end])?,
        };
        let value = serde_json::to_value(continuation).map_err(|_| "INVALID_CURSOR")?;
        Some(format!("{INBOX_CURSOR_PREFIX}{}", cursor::encode(&value)?))
    } else if repeated {
        None
    } else {
        next.map(cursor::encode).transpose()?
    };
    let mut notices = Vec::new();
    let rows = entries[start..end]
        .iter()
        .map(|entry| {
            let (item, notice) = row(entry, fields, None, true)?;
            if let Some(notice) = notice {
                notices.push(notice);
            }
            Ok(item)
        })
        .collect::<Result<Vec<_>, &'static str>>()?;
    if let Some(token) = &next {
        notices.push(format!(
            "xyz-axi inbox list --limit {limit} --fields {} --cursor {token}",
            fields.join(",")
        ));
    }
    if rows.is_empty() && next.is_none() {
        notices.push("No subscription updates found".into());
    }
    if repeated {
        notices.push("Pagination stopped because the cursor repeated".into());
    }
    Ok(
        json!({"source":"inbox","refreshed":client.was_refreshed()?,"requested_limit":limit,"returned":rows.len(),"empty":rows.is_empty(),"description_truncated":rows.iter().any(|row| row.get("description_total_characters").is_some()),"has_more":next.is_some(),"next_cursor":next,"stop_reason":if repeated { "cursor_loop" } else if next.is_some() { "more_available" } else { "complete" },"rows":rows,"help":notices}),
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
        let root = client.request_json(Operation::TopListGet, Some(category), None)?;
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
            client.request_json(
                operation,
                None,
                Some(serde_json::to_vec(&payload).map_err(|_| "INVALID_REQUEST")?),
            )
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
                                    && let Some(target) = item.get("target")
                                {
                                    if let Some(items) = target.as_array() {
                                        for item in items {
                                            episodes
                                                .push(item.get("episode").unwrap_or(item).clone());
                                        }
                                    } else {
                                        episodes
                                            .push(target.get("episode").unwrap_or(target).clone());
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
        let (value, notice) = row(&episode, fields, category.map(|_| rows.len() + 1), false)?;
        if let Some(notice) = notice {
            notices.push(notice);
        }
        rows.push(value);
    }
    if let Some(token) = &next {
        notices.push(format!(
            "xyz-axi recommendations list --kind {kind} --max-pages {budget} --fields {} --cursor {token}", fields.join(",")
        ));
    }
    if rows.is_empty() && next.is_none() {
        notices.push("No recommendations found".into());
    }
    if stop == "cursor_loop" {
        notices.push("Pagination stopped because the cursor repeated".into());
    }
    Ok(
        json!({"source":"recommendations", "refreshed":client.was_refreshed()?, "kind":kind, "pages_fetched":pages, "stop_reason":stop, "next_cursor":next, "empty":rows.is_empty(), "has_more":next.is_some(), "description_truncated":rows.iter().any(|row| row.get("description_total_characters").is_some()), "returned":rows.len(), "rows":rows, "help":notices}),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn approved_lists_fall_back_from_blank_direct_podcast_id() {
        let episode = json!({"eid":"ep-a","title":"Episode","pid":"  ","podcast":{"pid":"show-a"}});
        for strict in [true, false] {
            let (result, _) = row(&episode, &["pid"], None, strict).unwrap();
            assert_eq!(result["pid"], "show-a");
        }
    }

    #[test]
    fn approved_inbox_is_strict_and_recommendations_tolerate_optional_damage() {
        let episode = json!({"eid":"ep-a", "title":"First episode", "podcast":{"title":42}, "duration":"invalid"});
        assert!(
            row(
                &episode,
                &["eid", "podcast_title", "duration_seconds"],
                None,
                true
            )
            .is_err()
        );
        let (result, _) = row(
            &episode,
            &["eid", "podcast_title", "duration_seconds"],
            None,
            false,
        )
        .unwrap();
        assert_eq!(result["eid"], "ep-a");
        assert_eq!(result["podcast_title"], Value::Null);
        assert_eq!(result["duration_seconds"], Value::Null);
    }
}
