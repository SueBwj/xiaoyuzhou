use crate::{
    account::AccountClient,
    account_reads,
    coordination::{self, CredentialStore},
    network::{ApiResponse, Operation},
};
use reqwest::header::HeaderMap;
use serde_json::{Value, json};
use std::sync::Mutex;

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
        account_reads::json_response(response(503, json!({"data":{}}))),
        Err("REQUEST_FAILED")
    );
    assert_eq!(
        account_reads::json_response(response(200, json!({"success":false}))),
        Err("REQUEST_FAILED")
    );
    assert_eq!(
        account_reads::json_response(ApiResponse {
            status: 200,
            headers: HeaderMap::new(),
            body: b"not json".to_vec()
        }),
        Err("INVALID_RESPONSE")
    );
}
