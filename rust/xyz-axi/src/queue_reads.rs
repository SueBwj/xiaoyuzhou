use crate::{
    account::AccountClient,
    account_reads,
    coordination::CredentialStore,
    network::{ApiResponse, Operation},
    progress_reads,
};
use reqwest::header::HeaderMap;
use serde_json::{Value, json};

struct Metadata {
    eid: String,
    pid: Option<String>,
    title: Option<String>,
    podcast: Option<String>,
    duration: Option<i64>,
}

pub fn list<S, T>(client: &AccountClient<S, T>, limit: usize) -> Result<(Value, u8), &'static str>
where
    S: CredentialStore + Sync,
    T: Fn(Operation, Option<&str>, HeaderMap, Option<Vec<u8>>) -> Result<ApiResponse, &'static str>
        + Send
        + Sync,
{
    if !(1..=100).contains(&limit) {
        return Err("INVALID_LIMIT");
    }
    let queue = account_reads::queue(client, 5)?;
    let selected = &queue.ids[..queue.ids.len().min(limit)];
    let (metadata, (mut progress, mut complete)) = std::thread::scope(|scope| {
        let episode_ids: Vec<_> = selected.iter().map(|id| (id.clone(), None)).collect();
        let progress = scope.spawn(move || progress_reads::fetch(client, &episode_ids));
        let mut metadata = Vec::new();
        for chunk in selected.chunks(4) {
            let results = std::thread::scope(|scope| {
                let handles: Vec<_> = chunk
                    .iter()
                    .map(|id| scope.spawn(move || episode(client, id)))
                    .collect();
                handles
                    .into_iter()
                    .map(|handle| handle.join().map_err(|_| "REQUEST_FAILED")?)
                    .collect::<Result<Vec<_>, _>>()
            })?;
            metadata.extend(results);
        }
        Ok::<_, &'static str>((metadata, progress.join().map_err(|_| "REQUEST_FAILED")??))
    })?;
    for item in &metadata {
        if let Some(state) = progress.get_mut(&item.eid) {
            if item
                .pid
                .as_ref()
                .is_some_and(|expected| state.pid.as_ref().is_some_and(|actual| actual != expected))
            {
                state.status = "rejected_anomaly";
                state.seconds = None;
                state.played_at = None;
                complete = false;
            }
        }
    }
    let rows: Vec<_> = metadata.iter().map(|item| {
        let state = progress.get(&item.eid);
        let seconds = state.and_then(|p| p.seconds.clone());
        let remaining = item.duration.zip(seconds.as_ref().and_then(Value::as_f64)).and_then(|(duration, progress)| {
            if progress >= 0.0 && progress.is_finite() { Some(duration.saturating_sub(progress.floor() as i64).max(0)) } else { None }
        });
        json!({"eid":item.eid,"title":item.title,"podcast_title":item.podcast,"duration_seconds":item.duration,"progress_seconds":seconds,"progress_status":state.map(|p| p.status).unwrap_or("unknown"),"remaining_seconds":remaining})
    }).collect();
    let mut value = json!({"source":"account","returned":rows.len(),"queue_count":queue.ids.len(),"truncated":queue.has_more || queue.ids.len() > limit,"has_more":queue.has_more || queue.ids.len() > limit,"rows":rows,"progress_coverage":if complete { "complete" } else { "partial" }});
    if selected.is_empty() {
        value["message"] = json!("Your playback queue is empty");
    } else if queue.has_more || queue.ids.len() > limit {
        value["help"] = json!(["Increase --limit up to 100 to show more queued episodes"]);
    }
    Ok((value, u8::from(!complete || queue.revision_changed)))
}

fn episode<S, T>(client: &AccountClient<S, T>, eid: &str) -> Result<Metadata, &'static str>
where
    S: CredentialStore,
    T: Fn(Operation, Option<&str>, HeaderMap, Option<Vec<u8>>) -> Result<ApiResponse, &'static str>
        + Send
        + Sync,
{
    let root = client.request_json(Operation::EpisodeGet, Some(eid), None)?;
    let data = root
        .get("data")
        .and_then(Value::as_object)
        .ok_or("INVALID_RESPONSE")?;
    if data.get("eid").and_then(Value::as_str).map(str::trim) != Some(eid) {
        return Err("INVALID_RESPONSE");
    }
    let podcast = data.get("podcast").and_then(Value::as_object);
    let direct = data
        .get("pid")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|id| !id.is_empty());
    let nested = podcast
        .and_then(|p| p.get("pid"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|id| !id.is_empty());
    if direct.is_some() && nested.is_some() && direct != nested {
        return Err("INVALID_RESPONSE");
    }
    let duration = match data.get("duration") {
        None | Some(Value::Null) => None,
        Some(value) => Some(crate::stats::non_negative_integer(value).ok_or("INVALID_RESPONSE")?),
    };
    let title = data
        .get("title")
        .and_then(Value::as_str)
        .map(crate::sanitize::plain_text);
    let name = podcast
        .and_then(|p| p.get("title"))
        .and_then(Value::as_str)
        .map(crate::sanitize::plain_text);
    Ok(Metadata {
        eid: eid.to_owned(),
        pid: direct.or(nested).map(str::to_owned),
        title,
        podcast: name,
        duration,
    })
}
