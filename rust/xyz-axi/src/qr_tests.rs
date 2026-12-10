use crate::{
    network::ApiResponse,
    qr_protocol::{self, Poll},
};
use reqwest::header::HeaderMap;
use serde_json::json;

fn response(value: serde_json::Value) -> ApiResponse {
    ApiResponse {
        status: 200,
        headers: HeaderMap::new(),
        body: serde_json::to_vec(&value).unwrap(),
    }
}

#[test]
fn approved_qr_service_codes_do_not_round_into_terminal_errors() {
    for code in ["403.00000000000000001", "1003.00000000000000001"] {
        let response = ApiResponse {
            status: 200,
            headers: HeaderMap::new(),
            body: format!(r#"{{"code":{code},"data":{{"id":"qr-session-1","status":"WAITING"}}}}"#)
                .into_bytes(),
        };
        assert!(qr_protocol::ticket(&response).is_ok(), "{code}");
        assert!(
            matches!(
                qr_protocol::poll(&response, "qr-session-1"),
                Ok(Poll::Waiting)
            ),
            "{code}"
        );
    }
    for (code, reason) in [(403, "FORBIDDEN"), (1003, "CHALLENGE_REQUIRED")] {
        let response =
            response(json!({"code":code,"data":{"id":"qr-session-1","status":"WAITING"}}));
        assert!(matches!(qr_protocol::ticket(&response), Err(actual) if actual == reason));
        assert!(
            matches!(qr_protocol::poll(&response, "qr-session-1"), Err(actual) if actual == reason)
        );
    }
}

#[test]
fn ticket_is_bounded_and_rejects_bad_expiry() {
    let value = json!({"data":{"id":"qr-session-1","url":"https://h5.xiaoyuzhoufm.com/oauth?qrcode_id=qr-session-1","expiresInSeconds":300,"pollIntervalSeconds":20}});
    let ticket = qr_protocol::ticket(&response(value)).unwrap();
    assert_eq!(ticket.id, "qr-session-1");
    assert_eq!(ticket.ttl.as_secs(), 120);
    assert_eq!(ticket.interval.as_secs(), 10);
    let invalid = json!({"data":{"id":"qr-session-1","expiresInSeconds":-1}});
    assert!(qr_protocol::ticket(&response(invalid)).is_err());
}

#[test]
fn stale_qr_response_is_rejected() {
    let value = json!({"data":{"id":"another-session","status":"WAITING"}});
    assert!(qr_protocol::poll(&response(value), "qr-session-1").is_err());
    let waiting = json!({"data":{"id":"qr-session-1","status":"SCANNED"}});
    assert!(matches!(
        qr_protocol::poll(&response(waiting), "qr-session-1"),
        Ok(Poll::Waiting)
    ));
}

#[test]
fn used_ticket_rejects_partial_tokens_but_accepts_null_with_headers() {
    let mut used = response(json!({"data":{"id":"qr-session-1","status":" USED "}}));
    assert!(matches!(
        qr_protocol::poll(&used, "qr-session-1"),
        Ok(Poll::Used)
    ));
    used.body = serde_json::to_vec(&json!({"data":{"id":"qr-session-1","status":"USED","x-jike-access-token":"synthetic-access"}})).unwrap();
    assert!(matches!(
        qr_protocol::poll(&used, "qr-session-1"),
        Err("INVALID_SESSION")
    ));
    used.body = serde_json::to_vec(&json!({"data":{"id":"qr-session-1","status":"USED","x-jike-access-token":null,"x-jike-refresh-token":null}})).unwrap();
    used.headers
        .insert("x-jike-access-token", "synthetic-access".parse().unwrap());
    used.headers
        .insert("x-jike-refresh-token", "synthetic-refresh".parse().unwrap());
    assert!(matches!(
        qr_protocol::poll(&used, "qr-session-1"),
        Ok(Poll::Confirmed { .. })
    ));
}
