use crate::network::Operation;
use crate::writes::{AccountTransport, Response, Transport};
use serde_json::json;

#[test]
fn adapter_preserves_conflict_status_and_serializes_json() {
    let mut adapter = AccountTransport(|operation, query: Option<&str>, body: Option<Vec<u8>>| {
        assert!(matches!(operation, Operation::PlaylistPatch));
        assert_eq!(query, None);
        assert_eq!(
            serde_json::from_slice::<serde_json::Value>(&body.unwrap()).unwrap(),
            json!({"base":"revision"})
        );
        Ok(Response {
            status: 409,
            body: serde_json::Value::Null,
        })
    });
    let result = adapter
        .request(
            Operation::PlaylistPatch,
            None,
            Some(json!({"base":"revision"})),
        )
        .unwrap();
    assert_eq!(result.status, 409);
    assert_eq!(result.body, serde_json::Value::Null);
}
