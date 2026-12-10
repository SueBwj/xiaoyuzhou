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

// The approved CLI contract retains the official-app QR challenge with a bounded expiry and polling interval.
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

// The original QR flow rejects a response belonging to another challenge.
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
