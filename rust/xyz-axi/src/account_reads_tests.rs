use crate::{
    account::AccountClient,
    account_reads,
    coordination::{self, CredentialStore},
    network::{ApiResponse, Operation},
};
use reqwest::header::HeaderMap;
use serde_json::{Value, json};
use std::sync::Mutex;
use unicode_segmentation::UnicodeSegmentation;

#[derive(Default)]
struct Store(Mutex<Option<(u64, Vec<u8>)>>);
impl CredentialStore for Store {
    fn load(&self) -> Result<Option<(u64, Vec<u8>)>, ()> {
        Ok(self.0.lock().unwrap().clone())
    }
    fn save(&self, generation: u64, bytes: &[u8]) -> Result<(), ()> {
        *self.0.lock().unwrap() = Some((generation, bytes.to_vec()));
        Ok(())
    }
    fn delete(&self) -> Result<bool, ()> {
        Ok(self.0.lock().unwrap().take().is_some())
    }
}

#[test]
fn approved_stats_use_profile_uid_and_keep_zero() {
    let dir = tempfile::tempdir().unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let store = Store::default();
    let session = json!({"accessToken":"synthetic-access","refreshToken":"synthetic-refresh","deviceId":"synthetic-device"});
    coordination::commit(
        dir.path(),
        &store,
        0,
        false,
        &serde_json::to_vec(&session).unwrap(),
    )
    .unwrap();
    let calls = Mutex::new(Vec::new());
    let client = AccountClient::new(
        dir.path(),
        store,
        |operation, query: Option<&str>, _: HeaderMap, _: Option<Vec<u8>>| {
            calls
                .lock()
                .unwrap()
                .push((format!("{operation:?}"), query.map(str::to_owned)));
            let value = match operation {
                Operation::ProfileGet => json!({"data":{"uid":"listener-1"}}),
                Operation::UserStatsGet => json!({"data":{"totalPlayedSeconds":0}}),
                _ => panic!("unexpected request"),
            };
            Ok(ApiResponse {
                status: 200,
                headers: HeaderMap::new(),
                body: serde_json::to_vec(&value).unwrap(),
            })
        },
    )
    .unwrap();
    let (stats, code) = account_reads::stats(&client).unwrap();
    assert_eq!(code, 0);
    assert_eq!(stats["total_played_seconds"], 0);
    assert_eq!(stats["total_played_status"], "present");
    assert_eq!(
        *calls.lock().unwrap(),
        vec![
            ("ProfileGet".to_owned(), None),
            ("UserStatsGet".to_owned(), Some("listener-1".to_owned()))
        ]
    );
}

#[test]
fn approved_reads_reject_http_and_application_failures() {
    let response = |status, body: Value| ApiResponse {
        status,
        headers: HeaderMap::new(),
        body: serde_json::to_vec(&body).unwrap(),
    };
    assert_eq!(
        account_reads::json_response(&response(503, json!({"data":{}}))),
        Err("REQUEST_FAILED")
    );
    assert_eq!(
        account_reads::json_response(&response(200, json!({"success":false}))),
        Err("REQUEST_FAILED")
    );
    assert_eq!(
        account_reads::json_response(&ApiResponse {
            status: 200,
            headers: HeaderMap::new(),
            body: b"not json".to_vec()
        }),
        Err("INVALID_RESPONSE")
    );
}

#[test]
fn approved_progress_reads_batch_twenty_and_preserve_zero() {
    let dir = tempfile::tempdir().unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let store = Store::default();
    let session = json!({"accessToken":"synthetic-access","refreshToken":"synthetic-refresh","deviceId":"synthetic-device"});
    coordination::commit(
        dir.path(),
        &store,
        0,
        false,
        &serde_json::to_vec(&session).unwrap(),
    )
    .unwrap();
    let sizes = Mutex::new(Vec::new());
    let client = AccountClient::new(
        dir.path(),
        store,
        |operation, _, _: HeaderMap, body: Option<Vec<u8>>| {
            assert!(matches!(operation, Operation::PlaybackProgressList));
            let input: Value = serde_json::from_slice(&body.unwrap()).unwrap();
            let ids = input["eids"].as_array().unwrap();
            sizes.lock().unwrap().push(ids.len());
            let rows: Vec<_> = ids
                .iter()
                .map(|id| json!({"eid":id,"pid":"show-a","progress":0}))
                .collect();
            Ok(ApiResponse {
                status: 200,
                headers: HeaderMap::new(),
                body: serde_json::to_vec(&json!({"data":rows})).unwrap(),
            })
        },
    )
    .unwrap();
    let episodes: Vec<_> = (0..21)
        .map(|i| (format!("episode-{i:02}"), Some("show-a".to_owned())))
        .collect();
    let (values, complete) = crate::progress_reads::fetch(&client, &episodes).unwrap();
    assert!(complete);
    assert_eq!(*sizes.lock().unwrap(), vec![20, 1]);
    assert_eq!(values["episode-00"].status, "present");
    assert_eq!(values["episode-00"].seconds, Some(json!(0)));
}

#[test]
fn approved_queue_pull_detects_cursor_loop() {
    let dir = tempfile::tempdir().unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let store = Store::default();
    let session = json!({"accessToken":"synthetic-access","refreshToken":"synthetic-refresh","deviceId":"synthetic-device"});
    coordination::commit(
        dir.path(),
        &store,
        0,
        false,
        &serde_json::to_vec(&session).unwrap(),
    )
    .unwrap();
    let calls = Mutex::new(0);
    let client = AccountClient::new(
        dir.path(),
        store,
        |operation, _, _: HeaderMap, _: Option<Vec<u8>>| {
            assert!(matches!(operation, Operation::PlaylistPull));
            let mut count = calls.lock().unwrap();
            *count += 1;
            let body = if *count == 1 {
                json!({"data":{"list":["ep-a","ep-b"],"sha":"rev-1"},"loadMoreKey":"page-2"})
            } else {
                json!({"data":{"list":["ep-b","ep-c"],"sha":"rev-1"},"loadMoreKey":"page-2"})
            };
            Ok(ApiResponse {
                status: 200,
                headers: HeaderMap::new(),
                body: serde_json::to_vec(&body).unwrap(),
            })
        },
    )
    .unwrap();
    assert!(matches!(
        account_reads::queue(&client, 5),
        Err("INVALID_CURSOR")
    ));
    assert_eq!(*calls.lock().unwrap(), 2);
}

#[test]
fn approved_queue_list_resolves_metadata_and_remaining_seconds() {
    let dir = tempfile::tempdir().unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let store = Store::default();
    let session = json!({"accessToken":"synthetic-access","refreshToken":"synthetic-refresh","deviceId":"synthetic-device"});
    coordination::commit(
        dir.path(),
        &store,
        0,
        false,
        &serde_json::to_vec(&session).unwrap(),
    )
    .unwrap();
    let client = AccountClient::new(dir.path(), store, |operation, query: Option<&str>, _: HeaderMap, request_body: Option<Vec<u8>>| {
        let body = match operation {
            Operation::PlaylistPull => json!({"data":{"list":["ep-a","ep-b"],"sha":"rev-1"}}),
            Operation::EpisodeGet => json!({"data":{"eid":query.unwrap(),"title":"Episode","duration":120,"podcast":{"pid":"show-a","title":"A show"}}}),
            Operation::PlaybackProgressList => {
                let request: Value = serde_json::from_slice(request_body.as_deref().unwrap()).unwrap();
                let records: Vec<_> = request["eids"].as_array().unwrap().iter().map(|id| match id.as_str().unwrap() {
                    "ep-a" => json!({"eid":"ep-a","pid":"show-a","progress":30.5}),
                    "ep-b" => json!({"eid":"ep-b","pid":"show-a","progress":0}),
                    _ => panic!("unexpected episode"),
                }).collect();
                json!({"data":records})
            },
            _ => panic!("unexpected operation"),
        };
        Ok(ApiResponse { status: 200, headers: HeaderMap::new(), body: serde_json::to_vec(&body).unwrap() })
    }).unwrap();
    let (value, status) = crate::queue_reads::list(&client, 20).unwrap();
    assert_eq!(status, 0);
    assert_eq!(value["rows"][0]["eid"], "ep-a");
    assert_eq!(value["rows"][0]["remaining_seconds"], 90);
    assert_eq!(value["rows"][1]["remaining_seconds"], 120);
    let (limited, _) = crate::queue_reads::list(&client, 1).unwrap();
    assert_eq!(limited["truncated"], true);
    assert_eq!(limited["returned"], 1);
    assert!(limited["help"][0].as_str().unwrap().contains("--limit"));
}

#[test]
fn approved_queue_fetches_progress_and_metadata_concurrently() {
    use std::sync::mpsc;
    use std::time::Duration;
    let dir = tempfile::tempdir().unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let store = Store::default();
    let session = json!({"accessToken":"synthetic-access","refreshToken":"synthetic-refresh","deviceId":"synthetic-device"});
    coordination::commit(
        dir.path(),
        &store,
        0,
        false,
        &serde_json::to_vec(&session).unwrap(),
    )
    .unwrap();
    let (metadata_tx, metadata_rx) = mpsc::channel();
    let (progress_tx, progress_rx) = mpsc::channel();
    let metadata_rx = Mutex::new(metadata_rx);
    let progress_rx = Mutex::new(progress_rx);
    let client = AccountClient::new(dir.path(), store, |operation, _: Option<&str>, _: HeaderMap, _: Option<Vec<u8>>| {
        let body = match operation {
            Operation::PlaylistPull => json!({"data":{"list":["ep-a"],"sha":"rev-1"}}),
            Operation::EpisodeGet => { metadata_tx.send(()).unwrap(); progress_rx.lock().unwrap().recv_timeout(Duration::from_secs(2)).map_err(|_| "REQUEST_FAILED")?; json!({"data":{"eid":"ep-a","title":"Episode","duration":120,"podcast":{"pid":"show-a"}}}) },
            Operation::PlaybackProgressList => { progress_tx.send(()).unwrap(); metadata_rx.lock().unwrap().recv_timeout(Duration::from_secs(2)).map_err(|_| "REQUEST_FAILED")?; return Ok(ApiResponse { status: 200, headers: HeaderMap::new(), body: br#"{"data":[{"eid":"ep-a","pid":"show-a","progress":30.123456789012345678901}]}"#.to_vec() }); },
            _ => panic!("unexpected operation"),
        };
        Ok(ApiResponse { status: 200, headers: HeaderMap::new(), body: serde_json::to_vec(&body).unwrap() })
    }).unwrap();
    let (value, status) = crate::queue_reads::list(&client, 20).unwrap();
    assert_eq!(status, 0);
    assert_eq!(value["rows"][0]["remaining_seconds"], 90);
    let json_output = serde_json::to_string(&value).unwrap();
    let parsed: Value = serde_json::from_str(&json_output).unwrap();
    assert_eq!(
        parsed["rows"][0]["progress_seconds"],
        json!(30.123456789012344)
    );
    let toon = crate::toon::render(&value);
    let mut lines = toon.lines();
    let header = lines
        .by_ref()
        .find(|line| line.starts_with("rows[1]{"))
        .unwrap();
    let columns: Vec<_> = header
        .strip_prefix("rows[1]{")
        .unwrap()
        .strip_suffix("}:")
        .unwrap()
        .split(',')
        .collect();
    let cells: Vec<_> = lines.next().unwrap().trim().split(',').collect();
    assert_eq!(
        cells[columns
            .iter()
            .position(|name| *name == "progress_seconds")
            .unwrap()],
        "30.123456789012344"
    );
    assert_eq!(
        cells[columns
            .iter()
            .position(|name| *name == "remaining_seconds")
            .unwrap()],
        "90"
    );
}

#[test]
fn approved_account_history_joins_progress_and_preserves_zero() {
    let dir = tempfile::tempdir().unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let store = Store::default();
    let session = json!({"accessToken":"synthetic-access","refreshToken":"synthetic-refresh","deviceId":"synthetic-device"});
    coordination::commit(
        dir.path(),
        &store,
        0,
        false,
        &serde_json::to_vec(&session).unwrap(),
    )
    .unwrap();
    let client = AccountClient::new(dir.path(), store, |operation, _, _: HeaderMap, _: Option<Vec<u8>>| {
        let body = match operation {
            Operation::HistoryList => json!({"data":[{"episode":{"eid":"ep-a","title":"First episode","podcast":{"pid":"show-a","title":"A show"}}}]}),
            Operation::PlaybackProgressList => json!({"data":[{"eid":"ep-a","pid":"show-a","progress":0,"playedAt":"2026-01-01T10:30:00Z"}]}),
            _ => panic!("unexpected operation"),
        };
        Ok(ApiResponse { status: 200, headers: HeaderMap::new(), body: serde_json::to_vec(&body).unwrap() })
    }).unwrap();
    let (value, status) = crate::history_reads::list(&client, None, 20, false).unwrap();
    assert_eq!(status, 0);
    assert_eq!(value["rows"][0]["eid"], "ep-a");
    assert_eq!(value["rows"][0]["progress_seconds"], 0);
    assert_eq!(value["rows"][0]["progress_status"], "present");
    assert_eq!(value["rows"][0]["played_at"], "2026-01-01T10:30:00Z");
    assert_eq!(value["history_coverage"], "complete");
}

#[test]
fn approved_history_hides_service_cursor_and_accepts_its_opaque_token() {
    let dir = tempfile::tempdir().unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let store = Store::default();
    let session = json!({"accessToken":"synthetic-access","refreshToken":"synthetic-refresh","deviceId":"synthetic-device"});
    coordination::commit(
        dir.path(),
        &store,
        0,
        false,
        &serde_json::to_vec(&session).unwrap(),
    )
    .unwrap();
    let calls = Mutex::new(Vec::new());
    let client = AccountClient::new(dir.path(), store, |operation, _: Option<&str>, _: HeaderMap, body: Option<Vec<u8>>| {
        let response = match operation {
            Operation::HistoryList => {
                let input: Value = serde_json::from_slice(body.as_deref().unwrap()).unwrap();
                calls.lock().unwrap().push(input.clone());
                if input.get("loadMoreKey").is_none() { json!({"data":[{"episode":{"eid":"ep-a","title":"First episode"}}],"loadMoreKey":"server-private-key"}) }
                else { assert_eq!(input["loadMoreKey"], "server-private-key"); json!({"data":[]}) }
            }
            Operation::PlaybackProgressList => json!({"data":[]}),
            _ => panic!("unexpected operation"),
        };
        Ok(ApiResponse { status: 200, headers: HeaderMap::new(), body: serde_json::to_vec(&response).unwrap() })
    }).unwrap();
    let (first, _) = crate::history_reads::list(&client, None, 1, false).unwrap();
    let token = first["next_cursor"].as_str().unwrap();
    assert!(token.starts_with("cur1:"));
    assert!(
        !serde_json::to_string(&first)
            .unwrap()
            .contains("server-private-key")
    );
    let (next, _) = crate::history_reads::list(&client, Some(token), 1, false).unwrap();
    assert_eq!(next["returned"], 0);
    let (recent, _) = crate::history_reads::list(&client, None, 1, true).unwrap();
    assert_eq!(recent["returned"], 1);
    assert_eq!(recent["has_more"], true);
    assert_eq!(
        recent["help"],
        json!(["Run xyz-axi history list to see more entries"])
    );
    assert_eq!(calls.lock().unwrap().len(), 3);
}

#[test]
fn approved_account_history_summary_counts_distinct_and_duplicates() {
    let dir = tempfile::tempdir().unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let store = Store::default();
    let session = json!({"accessToken":"synthetic-access","refreshToken":"synthetic-refresh","deviceId":"synthetic-device"});
    coordination::commit(
        dir.path(),
        &store,
        0,
        false,
        &serde_json::to_vec(&session).unwrap(),
    )
    .unwrap();
    let client = AccountClient::new(dir.path(), store, |operation, _, _: HeaderMap, _: Option<Vec<u8>>| {
        assert!(matches!(operation, Operation::HistoryList));
        Ok(ApiResponse { status: 200, headers: HeaderMap::new(), body: serde_json::to_vec(&json!({"data":[{"episode":{"eid":"ep-a","pid":"show-a"}},{"episode":{"eid":"ep-a","pid":"show-a"}},{"episode":{"eid":"ep-b"}}]})).unwrap() })
    }).unwrap();
    let (result, status) = crate::history_reads::summary(&client, 2).unwrap();
    assert_eq!(status, 0);
    assert_eq!(result["distinct_episode_count"], 2);
    assert_eq!(result["duplicate_episode_id_count"], 1);
    assert_eq!(result["distinct_podcast_count"], 1);
    assert_eq!(result["missing_podcast_id_count"], 1);
}

#[test]
fn approved_inbox_reports_description_length_and_actionable_cursor() {
    let dir = tempfile::tempdir().unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let store = Store::default();
    let session = json!({"accessToken":"synthetic-access","refreshToken":"synthetic-refresh","deviceId":"synthetic-device"});
    coordination::commit(
        dir.path(),
        &store,
        0,
        false,
        &serde_json::to_vec(&session).unwrap(),
    )
    .unwrap();
    let client = AccountClient::new(dir.path(), store, |operation, _, _: HeaderMap, _: Option<Vec<u8>>| {
        assert!(matches!(operation, Operation::InboxList));
        let body = json!({"data":[{"eid":"ep-a","title":"First episode","description":"e\u{301}".repeat(1001)}],"loadMoreKey":{"skip":20}});
        Ok(ApiResponse { status:200, headers:HeaderMap::new(), body:serde_json::to_vec(&body).unwrap() })
    }).unwrap();
    let result = crate::episode_lists::inbox(&client, 20, None, &["eid", "description"]).unwrap();
    assert_eq!(result["rows"][0]["description_total_characters"], 1001);
    assert_eq!(
        result["rows"][0]["description"]
            .as_str()
            .unwrap()
            .graphemes(true)
            .count(),
        1000
    );
    assert_eq!(result["next_cursor"], "cur1:eyJza2lwIjoyMH0");
    assert_eq!(result["help"][0], "xyz-axi episode view ep-a --full");
    assert_eq!(
        result["help"][1],
        "xyz-axi inbox list --limit 20 --fields eid,description --cursor cur1:eyJza2lwIjoyMH0"
    );
}

#[test]
fn inbox_limit_preserves_the_remainder_of_an_oversized_service_page() {
    use std::sync::atomic::{AtomicBool, Ordering};

    let dir = tempfile::tempdir().unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let store = Store::default();
    let session = json!({"accessToken":"synthetic-access","refreshToken":"synthetic-refresh","deviceId":"synthetic-device"});
    coordination::commit(
        dir.path(),
        &store,
        0,
        false,
        &serde_json::to_vec(&session).unwrap(),
    )
    .unwrap();
    let changed = AtomicBool::new(false);
    let client = AccountClient::new(dir.path(), store, |operation, _, _: HeaderMap, body: Option<Vec<u8>>| {
        assert!(matches!(operation, Operation::InboxList));
        let request: Value = serde_json::from_slice(&body.unwrap()).unwrap();
        let data = if let Some(key) = request.get("loadMoreKey") {
            assert_eq!(key, &json!({"skip":3}));
            assert_eq!(request["limit"], 7);
            json!({"data":[{"eid":"ep-d"}]})
        } else {
            assert_eq!(request["limit"], 1);
            let first = if changed.load(Ordering::Relaxed) { "new-item" } else { "ep-a" };
            json!({"data":[{"eid":first},{"eid":"ep-b"},{"eid":"ep-c"}],"loadMoreKey":{"skip":3}})
        };
        Ok(ApiResponse {status:200, headers:HeaderMap::new(), body:serde_json::to_vec(&data).unwrap()})
    }).unwrap();
    let first = crate::episode_lists::inbox(&client, 1, None, &["eid"]).unwrap();
    assert_eq!(first["rows"], json!([{"eid":"ep-a"}]));
    assert_eq!(first["has_more"], true);
    let next = first["next_cursor"].as_str().unwrap();
    assert!(crate::episode_lists::valid_inbox_cursor(next));
    assert!(crate::cursor::decode(next).is_err());

    let second = crate::episode_lists::inbox(&client, 2, Some(next), &["eid"]).unwrap();
    assert_eq!(second["rows"], json!([{"eid":"ep-b"},{"eid":"ep-c"}]));
    let third =
        crate::episode_lists::inbox(&client, 7, second["next_cursor"].as_str(), &["eid"]).unwrap();
    assert_eq!(third["rows"], json!([{"eid":"ep-d"}]));
    assert_eq!(third["has_more"], false);

    changed.store(true, Ordering::Relaxed);
    assert_eq!(
        crate::episode_lists::inbox(&client, 2, Some(next), &["eid"]),
        Err("INBOX_PAGE_CHANGED")
    );
}

#[test]
fn approved_inbox_reports_refresh_after_authentication_recovery() {
    let dir = tempfile::tempdir().unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let store = Store::default();
    let session =
        json!({"accessToken":"old-access","refreshToken":"old-refresh","deviceId":"device-a"});
    coordination::commit(
        dir.path(),
        &store,
        0,
        false,
        &serde_json::to_vec(&session).unwrap(),
    )
    .unwrap();
    let client = AccountClient::new(dir.path(), store, |operation, _, headers: HeaderMap, _| {
        let body = match operation {
            Operation::InboxList if headers["x-jike-access-token"] == "old-access" => {
                json!({"code":401})
            }
            Operation::RefreshToken => {
                json!({"x-jike-access-token":"new-access","x-jike-refresh-token":"new-refresh"})
            }
            Operation::InboxList => json!({"data":[]}),
            _ => panic!("unexpected operation"),
        };
        Ok(ApiResponse {
            status: 200,
            headers: HeaderMap::new(),
            body: serde_json::to_vec(&body).unwrap(),
        })
    })
    .unwrap();
    let output = crate::episode_lists::inbox(&client, 20, None, &["eid"]).unwrap();
    assert_eq!(output["refreshed"], true);
    assert_eq!(output["empty"], true);
}

#[test]
fn approved_recommendations_support_five_sources() {
    let dir = tempfile::tempdir().unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let store = Store::default();
    let session = json!({"accessToken":"synthetic-access","refreshToken":"synthetic-refresh","deviceId":"synthetic-device"});
    coordination::commit(
        dir.path(),
        &store,
        0,
        false,
        &serde_json::to_vec(&session).unwrap(),
    )
    .unwrap();
    let calls = Mutex::new(Vec::new());
    let client = AccountClient::new(dir.path(), store, |operation, query: Option<&str>, _: HeaderMap, _: Option<Vec<u8>>| {
        let episode = json!({"eid":"ep-a","title":"First episode"});
        let mut calls = calls.lock().unwrap();
        let body = match operation {
            Operation::TopListGet => {
                let expected = ["HOT_EPISODES_IN_24_HOURS", "SKYROCKET_EPISODES", "NEW_STAR_EPISODES"][calls.len()];
                assert_eq!(query, Some(expected));
                calls.push(expected.to_owned());
                json!({"data":{"category":expected,"targetType":"EPISODE","items":[{"item":episode}]}})
            }
            Operation::EditorPickList => { calls.push("editor".into()); json!({"data":[{"picks":[{"episode":episode}]}]}) },
            Operation::DiscoveryFeedList => { calls.push("for-you".into()); json!({"data":[{"type":"DISCOVERY_PICK","data":{"episode":episode}}]}) },
            _ => panic!("unexpected operation"),
        };
        Ok(ApiResponse { status:200, headers:HeaderMap::new(), body:serde_json::to_vec(&body).unwrap() })
    }).unwrap();
    for kind in ["hot", "trending", "new", "editor", "for-you"] {
        let result =
            crate::episode_lists::recommendations(&client, kind, None, 1, &["eid", "title"])
                .unwrap();
        assert_eq!(result["rows"][0]["eid"], "ep-a");
        assert_eq!(result["kind"], kind);
    }
    assert_eq!(
        *calls.lock().unwrap(),
        [
            "HOT_EPISODES_IN_24_HOURS",
            "SKYROCKET_EPISODES",
            "NEW_STAR_EPISODES",
            "editor",
            "for-you"
        ]
    );
}
