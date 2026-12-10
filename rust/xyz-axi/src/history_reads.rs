use crate::{
    account::AccountClient,
    coordination::CredentialStore,
    network::{ApiResponse, Operation},
    progress_reads,
};
use reqwest::header::HeaderMap;
use serde_json::{Value, json};
use std::collections::HashSet;

fn validated_episode(entry: &Value) -> Result<&serde_json::Map<String, Value>, &'static str> {
    let episode = entry
        .get("episode")
        .and_then(Value::as_object)
        .ok_or("INVALID_RESPONSE")?;
    for key in ["eid", "pid", "title"] {
        if episode
            .get(key)
            .is_some_and(|v| !v.is_null() && !v.is_string())
        {
            return Err("INVALID_RESPONSE");
        }
    }
    if episode
        .get("podcast")
        .is_some_and(|v| !v.is_null() && !v.is_object())
        || episode
            .get("duration")
            .is_some_and(|v| !v.is_null() && crate::stats::non_negative_integer(v).is_none())
        || episode
            .get("isFinished")
            .is_some_and(|v| !v.is_null() && !v.is_boolean())
    {
        return Err("INVALID_RESPONSE");
    }
    let podcast = episode.get("podcast").and_then(Value::as_object);
    if podcast.is_some_and(|p| {
        ["pid", "title"]
            .iter()
            .any(|key| p.get(*key).is_some_and(|v| !v.is_null() && !v.is_string()))
    }) {
        return Err("INVALID_RESPONSE");
    }
    Ok(episode)
}

pub fn list<S, T>(
    client: &AccountClient<S, T>,
    initial: Option<&str>,
    limit: usize,
    recent: bool,
) -> Result<(Value, u8), &'static str>
where
    S: CredentialStore,
    T: Fn(Operation, Option<&str>, HeaderMap, Option<Vec<u8>>) -> Result<ApiResponse, &'static str>
        + Send
        + Sync,
{
    if !(1..=100).contains(&limit) {
        return Err("INVALID_LIMIT");
    }
    let mut cursor = initial
        .map(crate::cursor::decode)
        .transpose()?
        .map(|v| v.as_str().map(str::to_owned).ok_or("INVALID_CURSOR"))
        .transpose()?;
    let mut seen = HashSet::new();
    if let Some(value) = &cursor {
        seen.insert(value.clone());
    }
    let mut records = Vec::new();
    let mut next = None;
    for _ in 0..if recent { 1 } else { 5 } {
        let payload = cursor
            .as_ref()
            .map_or_else(|| json!({}), |v| json!({"loadMoreKey":v}));
        let root = client.request_json(
            Operation::HistoryList,
            None,
            Some(serde_json::to_vec(&payload).map_err(|_| "INVALID_REQUEST")?),
        )?;
        let data = root.get("data").ok_or("INVALID_RESPONSE")?;
        let (entries, raw_cursor) = if let Some(entries) = data.as_array() {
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
        next = match raw_cursor {
            None | Some(Value::Null) => None,
            Some(Value::String(s)) if s.is_empty() => None,
            Some(Value::String(s)) if !s.trim().is_empty() => Some(s.trim().to_owned()),
            _ => return Err("INVALID_CURSOR"),
        };
        if entries.is_empty() && next.is_some() {
            return Err("INVALID_CURSOR");
        }
        for entry in entries {
            let episode = validated_episode(entry)?;
            let podcast = episode.get("podcast").and_then(Value::as_object);
            let direct = episode.get("pid").and_then(Value::as_str);
            let nested = podcast.and_then(|p| p.get("pid")).and_then(Value::as_str);
            if direct.is_some() && nested.is_some() && direct != nested {
                return Err("INVALID_RESPONSE");
            }
            records.push(json!({"eid":episode.get("eid"),"pid":direct.or(nested),"title":episode.get("title"),"podcast_title":podcast.and_then(|p| p.get("title")),"duration_seconds":episode.get("duration"),"is_finished":episode.get("isFinished")}));
        }
        let Some(value) = &next else {
            break;
        };
        if !seen.insert(value.clone()) {
            return Err("INVALID_CURSOR");
        }
        if records.len() >= limit {
            break;
        }
        cursor = Some(value.clone());
    }
    let sliced = records.len() > limit;
    records.truncate(limit);
    let ids: Vec<_> = records
        .iter()
        .filter_map(|row| {
            row.get("eid").and_then(Value::as_str).map(|id| {
                (
                    id.to_owned(),
                    row.get("pid").and_then(Value::as_str).map(str::to_owned),
                )
            })
        })
        .collect();
    let (progress, complete) = progress_reads::fetch(client, &ids)?;
    let rows: Vec<_> = records
        .into_iter()
        .map(|mut row| {
            let state = row
                .get("eid")
                .and_then(Value::as_str)
                .and_then(|id| progress.get(id.trim()));
            row["progress_seconds"] = state.and_then(|p| p.seconds.clone()).unwrap_or(Value::Null);
            row["progress_status"] = json!(state.map(|p| p.status).unwrap_or("unknown"));
            row["played_at"] = state
                .and_then(|p| p.played_at.as_ref())
                .map_or(Value::Null, |v| json!(v));
            for key in ["eid", "title", "podcast_title"] {
                if let Some(text) = row.get(key).and_then(Value::as_str) {
                    row[key] = json!(crate::sanitize::plain_text(text));
                }
            }
            row.as_object_mut().unwrap().remove("pid");
            row
        })
        .collect();
    let has_more = sliced || next.is_some();
    let output_cursor = if sliced || recent {
        None
    } else {
        next.as_ref()
            .map(|cursor| crate::cursor::encode(&json!(cursor)))
            .transpose()?
    };
    let mut value = json!({"source":"account","returned":rows.len(),"has_more":has_more,"next_cursor":output_cursor,"truncated":sliced,"history_coverage":if has_more { "partial" } else { "complete" },"progress_coverage":if complete { "complete" } else { "partial" },"rows":rows});
    if recent && (sliced || has_more) {
        value["help"] = json!(["Run xyz-axi history list to see more entries"]);
    } else if sliced {
        value["help"] = json!(["Increase --limit to include the rest of this page"]);
    } else if let Some(cursor) = output_cursor {
        value["help"] = json!([format!(
            "xyz-axi history list --limit {limit} --cursor {cursor}"
        )]);
    }
    if value["rows"].as_array().is_some_and(Vec::is_empty) {
        value["message"] = json!("No listening history found on this account");
    }
    Ok((value, u8::from(!complete)))
}

pub fn summary<S, T>(
    client: &AccountClient<S, T>,
    max_pages: usize,
) -> Result<(Value, u8), &'static str>
where
    S: CredentialStore,
    T: Fn(Operation, Option<&str>, HeaderMap, Option<Vec<u8>>) -> Result<ApiResponse, &'static str>
        + Send
        + Sync,
{
    if !(1..=20).contains(&max_pages) {
        return Err("INVALID_PAGE_BUDGET");
    }
    let mut cursor: Option<String> = None;
    let mut seen_cursors = HashSet::new();
    let mut episodes = HashSet::new();
    let mut podcasts = HashSet::new();
    let (
        mut count,
        mut missing_eid,
        mut duplicate_eid,
        mut missing_pid,
        mut duplicate_pid,
        mut pages,
    ) = (0, 0, 0, 0, 0, 0);
    let mut has_more = false;
    for _ in 0..max_pages {
        let payload = cursor
            .as_ref()
            .map_or_else(|| json!({}), |v| json!({"loadMoreKey":v}));
        let root = client.request_json(
            Operation::HistoryList,
            None,
            Some(serde_json::to_vec(&payload).map_err(|_| "INVALID_REQUEST")?),
        )?;
        let data = root.get("data").ok_or("INVALID_RESPONSE")?;
        let (entries, next) = if let Some(items) = data.as_array() {
            (items, root.get("loadMoreKey"))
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
        let next = match next {
            None | Some(Value::Null) => None,
            Some(Value::String(s)) if s.is_empty() => None,
            Some(Value::String(s)) if !s.trim().is_empty() => Some(s.trim().to_owned()),
            _ => return Err("INVALID_CURSOR"),
        };
        if entries.is_empty() && next.is_some() {
            return Err("INVALID_CURSOR");
        }
        for entry in entries {
            let episode = validated_episode(entry)?;
            let eid = episode
                .get("eid")
                .filter(|v| !v.is_null())
                .map(|v| v.as_str().ok_or("INVALID_RESPONSE"))
                .transpose()?;
            let direct = episode
                .get("pid")
                .filter(|v| !v.is_null())
                .map(|v| v.as_str().ok_or("INVALID_RESPONSE"))
                .transpose()?;
            let podcast = episode
                .get("podcast")
                .filter(|v| !v.is_null())
                .map(|v| v.as_object().ok_or("INVALID_RESPONSE"))
                .transpose()?;
            let nested = podcast
                .and_then(|p| p.get("pid"))
                .filter(|v| !v.is_null())
                .map(|v| v.as_str().ok_or("INVALID_RESPONSE"))
                .transpose()?;
            if direct.is_some() && nested.is_some() && direct != nested {
                return Err("INVALID_RESPONSE");
            }
            count += 1;
            match eid.map(str::trim).filter(|s| !s.is_empty()) {
                Some(id) if !episodes.insert(id.to_owned()) => duplicate_eid += 1,
                Some(_) => {}
                None => missing_eid += 1,
            }
            match direct.or(nested).map(str::trim).filter(|s| !s.is_empty()) {
                Some(id) if !podcasts.insert(id.to_owned()) => duplicate_pid += 1,
                Some(_) => {}
                None => missing_pid += 1,
            }
        }
        pages += 1;
        has_more = next.is_some();
        let Some(next) = next else {
            break;
        };
        if !seen_cursors.insert(next.clone()) {
            return Err("INVALID_CURSOR");
        }
        cursor = Some(next);
    }
    let mut value = json!({"source":"account", "pages_fetched":pages, "max_pages":max_pages, "history_count":count, "distinct_episode_count":episodes.len(), "missing_episode_id_count":missing_eid, "duplicate_episode_id_count":duplicate_eid, "distinct_podcast_count":podcasts.len(), "missing_podcast_id_count":missing_pid, "duplicate_podcast_id_count":duplicate_pid, "has_more":has_more, "history_coverage":if has_more { "partial" } else { "complete" }});
    if count == 0 {
        value["message"] = json!("No listening history found on this account");
    }
    Ok((value, 0))
}
