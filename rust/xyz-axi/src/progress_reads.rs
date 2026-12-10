use crate::{
    account::AccountClient,
    account_reads::json_response,
    coordination::CredentialStore,
    network::{ApiResponse, Operation},
};
use reqwest::header::HeaderMap;
use serde_json::{Value, json};
use std::collections::{HashMap, HashSet};

pub struct Progress {
    pub status: &'static str,
    pub seconds: Option<Value>,
}

pub fn fetch<S, T>(
    client: &AccountClient<S, T>,
    episodes: &[(String, Option<String>)],
) -> Result<(HashMap<String, Progress>, bool), &'static str>
where
    S: CredentialStore,
    T: Fn(Operation, Option<&str>, HeaderMap, Option<Vec<u8>>) -> Result<ApiResponse, &'static str>
        + Send
        + Sync,
{
    let mut unique: HashMap<String, Option<String>> = HashMap::new();
    let mut conflicts = HashSet::new();
    for (eid, pid) in episodes {
        let eid = eid.trim();
        if eid.is_empty() {
            continue;
        }
        if let Some(old) = unique.get(eid) {
            if old.is_some() && pid.is_some() && old != pid {
                conflicts.insert(eid.to_owned());
            }
        } else {
            unique.insert(eid.to_owned(), pid.clone());
        }
    }
    let mut result = HashMap::new();
    let mut complete = conflicts.is_empty();
    for eid in &conflicts {
        result.insert(
            eid.clone(),
            Progress {
                status: "rejected_anomaly",
                seconds: None,
            },
        );
    }
    let mut ids: Vec<_> = unique
        .keys()
        .filter(|id| !conflicts.contains(*id))
        .cloned()
        .collect();
    ids.sort();
    for batch in ids.chunks(20) {
        let body = serde_json::to_vec(&json!({"eids":batch})).map_err(|_| "INVALID_REQUEST")?;
        let response =
            match client.request_checked(Operation::PlaybackProgressList, None, Some(body)) {
                Ok(response) => json_response(response),
                Err(
                    error @ ("AUTH_EXPIRED"
                    | "CHALLENGE_REQUIRED"
                    | "FORBIDDEN"
                    | "REFRESH_FAILED"
                    | "SESSION_CHANGED"
                    | "CREDENTIAL_UNREADABLE"
                    | "CREDENTIAL_SAVE_FAILED"),
                ) => return Err(error),
                Err(error) => Err(error),
            };
        let rows = response
            .as_ref()
            .ok()
            .and_then(|v| v.get("data"))
            .and_then(|v| {
                v.as_array()
                    .or_else(|| v.get("data").and_then(Value::as_array))
            });
        let Some(rows) = rows else {
            complete = false;
            for id in batch {
                result.insert(
                    id.clone(),
                    Progress {
                        status: "unverified_request_failed",
                        seconds: None,
                    },
                );
            }
            continue;
        };
        let mut seen = HashSet::new();
        for row in rows {
            let Some(id) = row
                .get("eid")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|id| !id.is_empty())
            else {
                complete = false;
                continue;
            };
            if !batch.iter().any(|item| item == id) || !seen.insert(id.to_owned()) {
                complete = false;
                continue;
            }
            let pid = row.get("pid").and_then(Value::as_str);
            let expected = unique.get(id).and_then(Option::as_deref);
            if pid.is_none() || expected.is_some_and(|value| Some(value) != pid) {
                complete = false;
                result.insert(
                    id.to_owned(),
                    Progress {
                        status: "rejected_anomaly",
                        seconds: None,
                    },
                );
                continue;
            }
            let (status, seconds) = match row.get("progress") {
                None => ("missing", None),
                Some(Value::Null) => ("explicit_null", None),
                Some(value) if value.as_f64().is_some_and(|n| n.is_finite() && n >= 0.0) => {
                    ("present", Some(value.clone()))
                }
                _ => {
                    complete = false;
                    ("rejected_anomaly", None)
                }
            };
            result.insert(id.to_owned(), Progress { status, seconds });
        }
        for id in batch {
            if !seen.contains(id) {
                result.insert(
                    id.clone(),
                    Progress {
                        status: "not_returned",
                        seconds: None,
                    },
                );
            }
        }
    }
    Ok((result, complete))
}
