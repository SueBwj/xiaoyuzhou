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

#[test]
fn conflict_with_ack_stops_without_retry_but_empty_conflict_can_retry() {
    let mut count = 0;
    let mut contradictory =
        AccountTransport(|operation, _: Option<&str>, body: Option<Vec<u8>>| {
            count += 1;
            if matches!(operation, Operation::PlaylistPull) {
                Ok(response(200, json!({"data":{"list":[],"sha":"one"}})))
            } else {
                let body: serde_json::Value = serde_json::from_slice(&body.unwrap()).unwrap();
                Ok(response(
                    409,
                    json!({"data":{"kind":"ACK","id":body["id"],"sha":"two"}}),
                ))
            }
        });
    assert_eq!(
        writes::queue(&mut contradictory, "add", "episode-1").unwrap_err(),
        "MUTATION_UNCONFIRMED"
    );
    assert_eq!(count, 2);

    let mut count = 0;
    let mut empty_conflict = AccountTransport(|operation, _: Option<&str>, _: Option<Vec<u8>>| {
        count += 1;
        match (count, operation) {
            (1, Operation::PlaylistPull) => {
                Ok(response(200, json!({"data":{"list":[],"sha":"one"}})))
            }
            (2, Operation::PlaylistPatch) => Ok(ApiResponse {
                status: 409,
                headers: Default::default(),
                body: vec![],
            }),
            (3, Operation::PlaylistPull) => Ok(response(
                200,
                json!({"data":{"list":["episode-1"],"sha":"two"}}),
            )),
            _ => panic!("unexpected request"),
        }
    });
    assert_eq!(
        writes::queue(&mut empty_conflict, "add", "episode-1").unwrap()["status"],
        "noop"
    );
    assert_eq!(count, 3);
}

#[test]
fn conflict_retry_requires_consistent_service_signals() {
    for (body, retry) in [
        (json!({"code":409,"message":"Conflict"}), true),
        (json!({"data":{"kind":"FIX"}}), true),
        (json!({"code":500,"data":{"kind":"FIX"}}), false),
        (
            json!({"code":409,"success":true,"data":{"kind":"FIX"}}),
            false,
        ),
        (json!({"code":409,"data":{"kind":"ACK"}}), false),
    ] {
        let mut count = 0;
        let mut client = AccountTransport(|operation, _: Option<&str>, _: Option<Vec<u8>>| {
            count += 1;
            match (count, operation) {
                (1, Operation::PlaylistPull) => {
                    Ok(response(200, json!({"data":{"list":[],"sha":"one"}})))
                }
                (2, Operation::PlaylistPatch) => Ok(response(409, body.clone())),
                (3, Operation::PlaylistPull) => Ok(response(
                    200,
                    json!({"data":{"list":["episode-1"],"sha":"two"}}),
                )),
                _ => panic!("unexpected request"),
            }
        });
        let result = writes::queue(&mut client, "add", "episode-1");
        if retry {
            assert_eq!(result.unwrap()["status"], "noop");
            assert_eq!(count, 3);
        } else {
            assert_eq!(result.unwrap_err(), "MUTATION_UNCONFIRMED");
            assert_eq!(count, 2);
        }
    }
}
