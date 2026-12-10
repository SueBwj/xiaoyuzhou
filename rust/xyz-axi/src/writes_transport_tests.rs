use crate::{
    network::{ApiResponse, Operation},
    writes::{self, AccountTransport},
};
use serde_json::json;

fn response(status: u16, body: serde_json::Value) -> ApiResponse {
    ApiResponse {
        status,
        headers: Default::default(),
        body: serde_json::to_vec(&body).unwrap(),
    }
}

#[test]
fn ambiguous_patch_failure_is_not_retried_by_domain_logic() {
    let mut calls = Vec::new();
    let mut transport = AccountTransport(|operation, _: Option<&str>, _: Option<Vec<u8>>| {
        calls.push(operation);
        if matches!(operation, Operation::PlaylistPull) {
            Ok(response(200, json!({"data":{"list":[],"sha":"one"}})))
        } else {
            Err("NETWORK_ERROR")
        }
    });
    assert_eq!(
        writes::queue(&mut transport, "add", "episode-1").unwrap_err(),
        "NETWORK_ERROR"
    );
    assert_eq!(calls.len(), 2);
    assert!(matches!(calls[1], Operation::PlaylistPatch));
}

#[test]
fn failed_readback_after_ack_does_not_send_another_patch() {
    let mut calls = Vec::new();
    let mut transport = AccountTransport(|operation, _: Option<&str>, body: Option<Vec<u8>>| {
        calls.push(operation);
        match calls.len() {
            1 => Ok(response(200, json!({"data":{"list":[],"sha":"one"}}))),
            2 => {
                let body: serde_json::Value = serde_json::from_slice(&body.unwrap()).unwrap();
                Ok(response(
                    200,
                    json!({"data":{"kind":"ACK","id":body["id"],"sha":"two"}}),
                ))
            }
            _ => Err("NETWORK_ERROR"),
        }
    });
    assert_eq!(
        writes::queue(&mut transport, "add", "episode-1").unwrap_err(),
        "NETWORK_ERROR"
    );
    assert_eq!(calls.len(), 3);
    assert_eq!(
        calls
            .iter()
            .filter(|op| matches!(op, Operation::PlaylistPatch))
            .count(),
        1
    );
}

#[test]
fn ambiguous_progress_failure_is_not_retried_by_domain_logic() {
    let mut calls = Vec::new();
    let mut transport = AccountTransport(|operation, _: Option<&str>, _: Option<Vec<u8>>| {
        calls.push(operation);
        if matches!(operation, Operation::EpisodeGet) {
            Ok(response(
                200,
                json!({"data":{"eid":"episode-1","pid":"podcast-1"}}),
            ))
        } else {
            Err("NETWORK_ERROR")
        }
    });
    assert_eq!(
        writes::progress(&mut transport, "episode-1", 1, "2026-12-10T02:30:00-08:00").unwrap_err(),
        "NETWORK_ERROR"
    );
    assert_eq!(calls.len(), 2);
    assert!(matches!(calls[1], Operation::PlaybackProgressUpdate));
}
