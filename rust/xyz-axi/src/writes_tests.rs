use crate::network::Operation;
use crate::writes::{self, Response, Transport};
use serde_json::{Value, json};
use std::collections::VecDeque;

struct Fixture {
    replies: VecDeque<Result<(u16, Value), &'static str>>,
    calls: Vec<(Operation, Option<String>, Option<Value>)>,
}
impl Fixture {
    fn new(replies: Vec<(u16, Value)>) -> Self {
        Self {
            replies: replies.into_iter().map(Ok).collect(),
            calls: Vec::new(),
        }
    }
    fn with_errors(replies: Vec<Result<(u16, Value), &'static str>>) -> Self {
        Self {
            replies: replies.into(),
            calls: Vec::new(),
        }
    }
}
impl Transport for Fixture {
    fn request(
        &mut self,
        operation: Operation,
        query: Option<&str>,
        body: Option<Value>,
    ) -> Result<Response, &'static str> {
        let reply = self.replies.pop_front().expect("unexpected request");
        self.calls
            .push((operation, query.map(str::to_owned), body.clone()));
        let mut reply = reply?;
        if reply
            .1
            .pointer("/data/kind")
            .and_then(Value::as_str)
            .map(str::trim)
            == Some("ACK")
            && reply.1.pointer("/data/id").is_none()
        {
            reply.1["data"]["id"] = body.as_ref().unwrap()["id"].clone();
        }
        if !(matches!(operation, Operation::PlaylistPatch) && reply.0 == 409) {
            reply.1 = crate::account_reads::checked_response(reply.0, Ok(reply.1))?;
        }
        Ok(Response {
            status: reply.0,
            body: reply.1,
        })
    }
}
fn page(items: Value, sha: &str) -> (u16, Value) {
    (200, json!({"data":{"list":items,"sha":sha}}))
}
fn ack() -> (u16, Value) {
    (200, json!({"data":{"kind":"ACK","sha":"next"}}))
}

#[test]
fn queue_retries_conflict_and_verifies_readback() {
    let mut f = Fixture::new(vec![
        page(json!(["other"]), "first"),
        (409, json!({})),
        page(json!(["other"]), "second"),
        ack(),
        page(json!(["episode-1", "other"]), "third"),
    ]);
    let result = writes::queue(&mut f, "add", "episode-1").unwrap();
    assert!(matches!(f.calls[0].0, Operation::PlaylistPull));
    assert!(matches!(f.calls[1].0, Operation::PlaylistPatch));
    assert!(matches!(f.calls[2].0, Operation::PlaylistPull));
    assert!(matches!(f.calls[3].0, Operation::PlaylistPatch));
    assert!(matches!(f.calls[4].0, Operation::PlaylistPull));
    assert!(f.calls.iter().all(|call| call.1.is_none()));
    assert_eq!(result["attempts"], 2);
    assert_eq!(result["verified"], true);
    assert_eq!(f.calls[1].2.as_ref().unwrap()["base"], "first");
    assert_eq!(f.calls[3].2.as_ref().unwrap()["base"], "second");
    assert_eq!(
        f.calls[3].2.as_ref().unwrap()["ops"],
        json!([{"action":"add","item":"episode-1","pos":0}])
    );
}

#[test]
fn queue_noop_and_remove_duplicate_positions() {
    let mut noop = Fixture::new(vec![page(json!(["episode-1"]), "one")]);
    assert_eq!(
        writes::queue(&mut noop, "add", "episode-1").unwrap()["status"],
        "noop"
    );
    assert_eq!(noop.calls.len(), 1);
    let mut f = Fixture::new(vec![
        page(json!(["episode-1", "other", "episode-1"]), "one"),
        ack(),
        page(json!(["other"]), "two"),
    ]);
    assert_eq!(
        writes::queue(&mut f, "remove", "episode-1").unwrap()["status"],
        "removed"
    );
    assert_eq!(
        f.calls[1].2.as_ref().unwrap()["ops"],
        json!([{"action":"rem","item":"episode-1","pos":2},{"action":"rem","item":"episode-1","pos":0}])
    );
}

#[test]
fn queue_rejects_exhausted_conflicts_and_bad_readback() {
    let mut f = Fixture::new(vec![
        page(json!([]), "a"),
        (200, json!({"data":{"kind":"FIX"}})),
        page(json!([]), "b"),
        (200, json!({"data":{"kind":"REJECT"}})),
        page(json!([]), "c"),
        (409, json!({})),
    ]);
    assert_eq!(
        writes::queue(&mut f, "add", "episode-1").unwrap_err(),
        "PLAYLIST_CONFLICT"
    );
    let mut mismatch = Fixture::new(vec![page(json!([]), "a"), ack(), page(json!([]), "b")]);
    assert_eq!(
        writes::queue(&mut mismatch, "add", "episode-1").unwrap_err(),
        "MUTATION_UNCONFIRMED"
    );
}

#[test]
fn progress_validates_and_sends_episode_pid_and_local_timestamp() {
    assert_eq!(
        writes::parse_progress(&["episode-1", "--seconds", "120"]).unwrap(),
        ("episode-1", 120)
    );
    assert_eq!(
        writes::parse_progress(&["--seconds", "120", "episode-1"]).unwrap(),
        ("episode-1", 120)
    );
    for args in [
        vec!["-episode", "--seconds", "1"],
        vec!["_episode", "--seconds", "1"],
        vec!["episode-1", "--seconds", "-1"],
        vec!["episode-1", "--seconds", "1.5"],
        vec!["episode-1", "--seconds", "9223372036854775808"],
        vec!["episode-1", "--seconds", "1", "extra"],
    ] {
        assert!(writes::parse_progress(&args).is_err());
    }
    let mut f = Fixture::new(vec![
        (
            200,
            json!({"data":{"eid":"episode-1","podcast":{"pid":"podcast-1"},"duration":3600}}),
        ),
        (200, json!({"success":true})),
    ]);
    let result = writes::progress(&mut f, "episode-1", 120, "2026-12-10T02:30:00-08:00").unwrap();
    assert!(matches!(f.calls[0].0, Operation::EpisodeGet));
    assert_eq!(f.calls[0].1.as_deref(), Some("episode-1"));
    assert!(matches!(f.calls[1].0, Operation::PlaybackProgressUpdate));
    assert_eq!(f.calls[1].1, None);
    assert_eq!(result["progress_seconds"], 120);
    assert_eq!(
        f.calls[1].2.as_ref().unwrap(),
        &json!({"data":[{"eid":"episode-1","pid":"podcast-1","progress":120,"playedAt":"2026-12-10T02:30:00-08:00"}]})
    );
}

#[test]
fn domain_does_not_retry_terminal_auth_errors() {
    let mut queue = Fixture::with_errors(vec![Ok(page(json!([]), "one")), Err("AUTH_EXPIRED")]);
    assert_eq!(
        writes::queue(&mut queue, "add", "episode-1").unwrap_err(),
        "AUTH_EXPIRED"
    );
    assert_eq!(queue.calls.len(), 2);
    let mut progress = Fixture::with_errors(vec![
        Ok((200, json!({"data":{"eid":"episode-1","pid":"podcast-1"}}))),
        Err("AUTH_EXPIRED"),
    ]);
    assert_eq!(
        writes::progress(&mut progress, "episode-1", 1, "2026-12-10T02:30:00-08:00").unwrap_err(),
        "AUTH_EXPIRED"
    );
    assert_eq!(progress.calls.len(), 2);
}

#[test]
fn queue_rejects_cursor_loops_and_unmatched_acknowledgements() {
    let mut looped = Fixture::new(vec![
        (
            200,
            json!({"data":{"list":["other"],"sha":"one"},"loadMoreKey":"next"}),
        ),
        (
            200,
            json!({"data":{"list":["other-2"],"sha":"one"},"loadMoreKey":"next"}),
        ),
    ]);
    assert_eq!(
        writes::queue(&mut looped, "add", "episode-1").unwrap_err(),
        "CURSOR_ANOMALY"
    );
    let mut wrong_id = Fixture::new(vec![
        page(json!([]), "one"),
        (200, json!({"data":{"kind":"ACK","id":"wrong","sha":"two"}})),
    ]);
    assert_eq!(
        writes::queue(&mut wrong_id, "add", "episode-1").unwrap_err(),
        "INVALID_RESPONSE"
    );
    let mut missing_sha = Fixture::new(vec![
        page(json!([]), "one"),
        (200, json!({"data":{"kind":"ACK"}})),
    ]);
    assert_eq!(
        writes::queue(&mut missing_sha, "add", "episode-1").unwrap_err(),
        "INVALID_RESPONSE"
    );
}

#[test]
fn service_errors_precede_conflict_retries_and_success() {
    let mut challenged =
        Fixture::with_errors(vec![Ok(page(json!([]), "one")), Err("CHALLENGE_REQUIRED")]);
    assert_eq!(
        writes::queue(&mut challenged, "add", "episode-1").unwrap_err(),
        "CHALLENGE_REQUIRED"
    );
    assert_eq!(challenged.calls.len(), 2);
    let mut progress = Fixture::new(vec![
        (200, json!({"data":{"eid":"episode-1","pid":"podcast-1"}})),
        (200, json!({"code":500.0})),
    ]);
    assert_eq!(
        writes::progress(&mut progress, "episode-1", 1, "2026-12-10T02:30:00-08:00").unwrap_err(),
        "REQUEST_FAILED"
    );
}

#[test]
fn accepts_trimmed_ack_and_integral_float_duration() {
    let mut queue = Fixture::new(vec![
        page(json!([]), "one"),
        (200, json!({"data":{"kind":" ACK ","sha":"two"}})),
        page(json!(["episode-1"]), "two"),
    ]);
    assert_eq!(
        writes::queue(&mut queue, "add", "episode-1").unwrap()["status"],
        "added"
    );
    let mut progress = Fixture::new(vec![
        (
            200,
            json!({"data":{"eid":"episode-1","pid":"podcast-1","duration":3600.0}}),
        ),
        (200, json!({})),
    ]);
    assert_eq!(
        writes::progress(&mut progress, "episode-1", 1, "2026-12-10T02:30:00-08:00").unwrap()["duration_seconds"],
        3600
    );
}

#[test]
fn episode_query_rejects_the_same_invalid_ids_as_writes() {
    for eid in ["-episode", "_episode", "episode/other"] {
        assert!(Operation::EpisodeGet.url(Some(eid)).is_err());
        let mut f = Fixture::new(vec![]);
        assert_eq!(
            writes::queue(&mut f, "add", eid).unwrap_err(),
            "VALIDATION_ERROR"
        );
        assert!(writes::parse_progress(&[eid, "--seconds", "1"]).is_err());
        assert!(f.calls.is_empty());
    }
}
