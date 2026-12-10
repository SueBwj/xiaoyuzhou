use serde_json::{Value, json};
use std::collections::{HashMap, HashSet};

const FIELDS: &[&str] = &[
    "eid",
    "title",
    "podcast_title",
    "progress_seconds",
    "progress_status",
];
pub const DEFAULT_FIELDS: &[&str] = &["eid", "title", "podcast_title", "progress_seconds"];

pub fn valid_fields(fields: &[&str]) -> bool {
    let mut seen = HashSet::new();
    !fields.is_empty()
        && fields
            .iter()
            .all(|field| FIELDS.contains(field) && seen.insert(*field))
}

#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
struct SnapshotInput {
    schema_version: String,
    exported_at: String,
    records: RecordsInput,
    metadata: Option<Box<serde_json::value::RawValue>>,
}
#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
struct RecordsInput {
    play_history: Vec<HistoryInput>,
    episode_progress: Vec<ProgressInput>,
}
#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
struct HistoryInput {
    eid: Option<String>,
    pid: Option<String>,
    title: Option<String>,
    podcast_title: Option<String>,
}
#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
struct ProgressInput {
    eid: String,
    record_status: String,
    progress_seconds: Option<Value>,
    field_states: Option<FieldsInput>,
}
#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
struct FieldsInput {
    progress_seconds: String,
}

fn swift_integer(value: &Value) -> Option<i64> {
    if let Some(value) = value.as_i64() {
        return Some(value);
    }
    let number = value.as_f64()?;
    if number.is_finite()
        && number.fract() == 0.0
        && number >= -9_223_372_036_854_775_808.0
        && number < 9_223_372_036_854_775_808.0
    {
        Some(number as i64)
    } else {
        None
    }
}

pub struct Snapshot {
    exported_at: String,
    history: Vec<Value>,
    progress: HashMap<String, Vec<Value>>,
    coverage: &'static str,
}

impl Snapshot {
    pub fn parse(bytes: &[u8]) -> Result<Self, &'static str> {
        let input: SnapshotInput =
            serde_json::from_slice(bytes).map_err(|_| "Invalid export JSON")?;
        if input.schema_version != "1.0.0" {
            return Err("Invalid or unsupported export JSON");
        }
        let exported_at = input.exported_at;
        let history: Vec<Value> = input.records.play_history.into_iter().map(|row| json!({"eid":row.eid,"pid":row.pid,"title":row.title,"podcastTitle":row.podcast_title})).collect();
        let mut progress: HashMap<String, Vec<Value>> = HashMap::new();
        for entry in input.records.episode_progress {
            let seconds = entry
                .progress_seconds
                .as_ref()
                .map(|v| swift_integer(v).ok_or("Invalid export JSON"))
                .transpose()?;
            let eid = entry.eid;
            let value = json!({"recordStatus":entry.record_status,"progressSeconds":seconds,"fieldStates":entry.field_states.map(|fields| json!({"progressSeconds":fields.progress_seconds}))});
            progress.entry(eid).or_default().push(value);
        }
        let metadata: Option<Value> = input
            .metadata
            .and_then(|raw| serde_json::from_str(raw.get()).ok());
        let source = metadata
            .as_ref()
            .and_then(|value| value.pointer("/sources/playHistory"));
        let coverage = if let Some(s) = source {
            let rows = s
                .get("rowCount")
                .and_then(swift_integer)
                .and_then(|v| u64::try_from(v).ok());
            let pages = s
                .get("pagesSucceeded")
                .and_then(swift_integer)
                .and_then(|v| u64::try_from(v).ok());
            let stop = s.get("stopReason").and_then(Value::as_str);
            let state = s.get("hasMoreState").and_then(Value::as_str);
            let valid_error = s
                .get("error")
                .is_none_or(|value| value.is_null() || value.is_object());
            if !s.is_object()
                || !valid_error
                || rows != Some(history.len() as u64)
                || pages.is_none()
            {
                "unknown"
            } else if stop == Some("exhausted")
                && state == Some("exhausted")
                && s.get("hasMore") == Some(&Value::Bool(false))
                && s.get("error").is_none_or(Value::is_null)
                && pages.unwrap() > 0
            {
                "complete"
            } else if stop == Some("max_pages_reached")
                && state == Some("more_available")
                && s.get("hasMore") == Some(&Value::Bool(true))
                && s.get("error").is_none_or(Value::is_null)
            {
                "partial"
            } else if matches!(
                stop,
                Some("cursor_anomaly" | "shape_anomaly" | "request_failed")
            ) && state == Some("unknown")
                && s.get("hasMore").is_none_or(Value::is_null)
            {
                "partial"
            } else {
                "unknown"
            }
        } else {
            "unknown"
        };
        Ok(Self {
            exported_at,
            history,
            progress,
            coverage,
        })
    }

    pub fn list(
        &self,
        limit: usize,
        fields: &[&str],
        exact: bool,
    ) -> Result<(Value, u8), &'static str> {
        if !(1..=100).contains(&limit) || !valid_fields(fields) {
            return Err("Invalid history fields or limit");
        }
        let rows: Vec<Value> = self
            .history
            .iter()
            .take(limit)
            .map(|row| {
                let eid = row.get("eid").and_then(Value::as_str);
                let key = eid
                    .map(|id| if exact { id } else { id.trim() })
                    .filter(|id| !id.trim().is_empty());
                let matches = key.and_then(|id| self.progress.get(id));
                let (status, seconds) = match matches.map(Vec::as_slice) {
                    Some([entry]) => match entry.get("recordStatus").and_then(Value::as_str) {
                        Some("returned") => match entry
                            .pointer("/fieldStates/progressSeconds")
                            .and_then(Value::as_str)
                        {
                            Some("present") => match entry
                                .get("progressSeconds")
                                .and_then(Value::as_i64)
                                .filter(|n| *n >= 0)
                            {
                                Some(n) => ("present", json!(n)),
                                None => ("unknown", Value::Null),
                            },
                            Some("missing") => ("missing", Value::Null),
                            Some("explicit_null") => ("explicit_null", Value::Null),
                            _ => ("unknown", Value::Null),
                        },
                        Some("not_returned") => ("not_returned", Value::Null),
                        Some("unverified_request_failed") => {
                            ("unverified_request_failed", Value::Null)
                        }
                        Some("rejected_anomaly") => ("rejected_anomaly", Value::Null),
                        _ => ("unknown", Value::Null),
                    },
                    Some(entries) if entries.len() > 1 => ("ambiguous", Value::Null),
                    _ => ("unknown", Value::Null),
                };
                let mut selected = serde_json::Map::new();
                for field in fields {
                    let value = match *field {
                        "eid" => row
                            .get("eid")
                            .and_then(Value::as_str)
                            .map_or(Value::Null, |v| json!(v)),
                        "title" => row
                            .get("title")
                            .and_then(Value::as_str)
                            .map_or(Value::Null, |v| json!(v)),
                        "podcast_title" => row
                            .get("podcastTitle")
                            .and_then(Value::as_str)
                            .map_or(Value::Null, |v| json!(v)),
                        "progress_seconds" => seconds.clone(),
                        "progress_status" => json!(status),
                        _ => unreachable!(),
                    };
                    selected.insert((*field).into(), value);
                }
                Value::Object(selected)
            })
            .collect();
        let mut output = json!({"source":"local_export", "exported_at":self.exported_at, "returned":rows.len(), "local_history_count":self.history.len(), "truncated":self.history.len() > rows.len(), "history_coverage":self.coverage, "rows":rows});
        if self.history.is_empty() {
            output["message"] = json!("No listening history in this export");
        }
        Ok((output, u8::from(self.coverage != "complete")))
    }

    pub fn summary(&self) -> (Value, u8) {
        fn counts(rows: &[Value], field: &str) -> (usize, usize, usize) {
            let mut ids = HashSet::new();
            let mut missing = 0;
            let mut duplicates = 0;
            for row in rows {
                match row
                    .get(field)
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
                    Some(id) if !ids.insert(id) => duplicates += 1,
                    Some(_) => {}
                    None => missing += 1,
                }
            }
            (ids.len(), missing, duplicates)
        }
        let (episodes, missing_episodes, duplicate_episodes) = counts(&self.history, "eid");
        let (podcasts, missing_podcasts, duplicate_podcasts) = counts(&self.history, "pid");
        let mut result = json!({"source":"local_export", "exported_at":self.exported_at, "local_history_count":self.history.len(), "distinct_episode_count":episodes, "missing_episode_id_count":missing_episodes, "duplicate_episode_id_count":duplicate_episodes, "distinct_podcast_count":podcasts, "missing_podcast_id_count":missing_podcasts, "duplicate_podcast_id_count":duplicate_podcasts, "history_coverage":self.coverage});
        if self.history.is_empty() {
            result["message"] = json!("No listening history in this export");
        }
        (result, u8::from(self.coverage != "complete"))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    const EXPORT: &str = r#"{"schemaVersion":"1.0.0","exportedAt":"2026-01-02T00:00:00Z","metadata":{"sources":{"playHistory":{"pagesSucceeded":1,"rowCount":4,"hasMore":false,"hasMoreState":"exhausted","stopReason":"exhausted"}}},"records":{"playHistory":[{"eid":"ep-a","pid":"show-a","title":"First episode","podcastTitle":"A show"},{"eid":"ep-b","pid":"show-a"},{"eid":"ep-a","pid":"show-a"},{"eid":" ","title":"Unknown"}],"episodeProgress":[{"eid":"ep-a","recordStatus":"returned","progressSeconds":0,"fieldStates":{"progressSeconds":"present"}},{"eid":"ep-b","recordStatus":"not_returned"}]}}"#;

    #[test]
    fn approved_snapshot_history_defaults_and_explicit_status() {
        let snapshot = Snapshot::parse(EXPORT.as_bytes()).unwrap();
        let (list, code) = snapshot.list(20, DEFAULT_FIELDS, false).unwrap();
        assert_eq!(code, 0);
        assert_eq!(
            list["rows"][0],
            json!({"eid":"ep-a","title":"First episode","podcast_title":"A show","progress_seconds":0})
        );
        let (list, _) = snapshot
            .list(20, &["eid", "progress_status"], false)
            .unwrap();
        assert_eq!(list["rows"][1]["progress_status"], "not_returned");
        assert!(snapshot.list(20, &["eid", "eid"], false).is_err());
    }
    #[test]
    fn approved_snapshot_summary_preserves_coverage_and_duplicates() {
        let snapshot = Snapshot::parse(EXPORT.as_bytes()).unwrap();
        let (summary, code) = snapshot.summary();
        assert_eq!(code, 0);
        assert_eq!(summary["distinct_episode_count"], 2);
        assert_eq!(summary["duplicate_episode_id_count"], 1);
        assert_eq!(summary["missing_episode_id_count"], 1);
        assert_eq!(summary["distinct_podcast_count"], 1);
        assert_eq!(summary["history_coverage"], "complete");
    }
    #[test]
    fn approved_snapshot_accepts_integral_decimal_and_rejects_wrong_shapes() {
        let mut export: Value = serde_json::from_str(EXPORT).unwrap();
        export["metadata"]["sources"]["playHistory"]["pagesSucceeded"] = json!(1.0);
        export["metadata"]["sources"]["playHistory"]["rowCount"] = json!(4.0);
        export["records"]["episodeProgress"][0]["progressSeconds"] = json!(0.0);
        let snapshot = Snapshot::parse(&serde_json::to_vec(&export).unwrap()).unwrap();
        let (rows, code) = snapshot.list(20, DEFAULT_FIELDS, false).unwrap();
        assert_eq!(code, 0);
        assert_eq!(rows["rows"][0]["progress_seconds"], 0);
        export["records"]["episodeProgress"][0]["progressSeconds"] = json!(0.5);
        assert!(Snapshot::parse(&serde_json::to_vec(&export).unwrap()).is_err());
        export["records"]["episodeProgress"][0]["progressSeconds"] = json!(0);
        export["records"]["episodeProgress"][0]["fieldStates"] = json!("bad");
        assert!(Snapshot::parse(&serde_json::to_vec(&export).unwrap()).is_err());
    }

    #[test]
    fn approved_snapshot_bad_source_error_is_unknown() {
        let mut export: Value = serde_json::from_str(EXPORT).unwrap();
        let source = &mut export["metadata"]["sources"]["playHistory"];
        source["stopReason"] = json!("request_failed");
        source["hasMoreState"] = json!("unknown");
        source["hasMore"] = Value::Null;
        source["error"] = json!("not an object");
        let snapshot = Snapshot::parse(&serde_json::to_vec(&export).unwrap()).unwrap();
        let (result, code) = snapshot.summary();
        assert_eq!(code, 1);
        assert_eq!(result["history_coverage"], "unknown");
    }

    #[test]
    fn approved_snapshot_empty_and_unknown_coverage_are_explicit() {
        let value = json!({"schemaVersion":"1.0.0","exportedAt":"2026-01-02T00:00:00Z","records":{"playHistory":[],"episodeProgress":[]}});
        let snapshot = Snapshot::parse(&serde_json::to_vec(&value).unwrap()).unwrap();
        let (output, code) = snapshot.list(20, DEFAULT_FIELDS, false).unwrap();
        assert_eq!(code, 1);
        assert_eq!(output["rows"], json!([]));
        assert_eq!(output["history_coverage"], "unknown");
        assert_eq!(output["message"], "No listening history in this export");
    }
}
