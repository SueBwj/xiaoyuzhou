use crate::{
    coordination::{self, CredentialStore},
    network::{ApiResponse, Operation},
    qr_live, tokens,
};
use reqwest::header::{HeaderMap, HeaderValue};
use serde_json::{Value, json};
use std::path::Path;

type TransportResult = Result<ApiResponse, &'static str>;

fn field<'a>(value: &'a Value, name: &str) -> Result<&'a str, &'static str> {
    value
        .get(name)
        .and_then(Value::as_str)
        .filter(|v| !v.trim().is_empty() && !v.chars().any(char::is_control))
        .ok_or("CREDENTIAL_UNREADABLE")
}

fn parse_session(bytes: &[u8]) -> Result<Value, &'static str> {
    let value: Value = serde_json::from_slice(bytes).map_err(|_| "CREDENTIAL_UNREADABLE")?;
    field(&value, "accessToken")?;
    field(&value, "refreshToken")?;
    field(&value, "deviceId")?;
    Ok(value)
}

fn expired(response: &ApiResponse) -> bool {
    response.status == 401
        || serde_json::from_slice::<Value>(&response.body)
            .ok()
            .and_then(|v| v.get("code").and_then(Value::as_i64))
            == Some(401)
}

fn refreshed<T>(transport: &mut T, bytes: &[u8]) -> Result<Vec<u8>, &'static str>
where
    T: FnMut(Operation, HeaderMap, Option<Vec<u8>>) -> TransportResult,
{
    let session = parse_session(bytes).map_err(|_| "REFRESH_FAILED")?;
    let mut headers = qr_live::app_headers(
        field(&session, "deviceId").map_err(|_| "REFRESH_FAILED")?,
        field(&session, "accessToken").map_err(|_| "REFRESH_FAILED")?,
    )
    .map_err(|_| "REFRESH_FAILED")?;
    headers.remove("x-jike-access-token");
    headers.insert(
        "content-type",
        HeaderValue::from_static("application/x-www-form-urlencoded; charset=utf-8"),
    );
    headers.insert(
        "x-jike-refresh-token",
        HeaderValue::from_str(field(&session, "refreshToken").map_err(|_| "REFRESH_FAILED")?)
            .map_err(|_| "REFRESH_FAILED")?,
    );
    let response =
        transport(Operation::RefreshToken, headers, None).map_err(|_| "REFRESH_FAILED")?;
    if let Some(reason) = crate::network::blocked(&response) {
        return Err(reason);
    }
    if !(200..300).contains(&response.status) {
        return Err("REFRESH_FAILED");
    }
    let body: Value = serde_json::from_slice(&response.body).unwrap_or(Value::Null);
    if body.get("success").and_then(Value::as_bool) == Some(false)
        || body
            .get("code")
            .and_then(Value::as_i64)
            .is_some_and(|v| v != 0 && v != 200)
    {
        return Err("REFRESH_FAILED");
    }
    let (access, refresh) = tokens::pair(&response.headers, &body).map_err(|_| "REFRESH_FAILED")?;
    serde_json::to_vec(&json!({"accessToken": access, "refreshToken": refresh, "deviceId": field(&session, "deviceId").map_err(|_| "REFRESH_FAILED")?, "savedAt": chrono::Utc::now().to_rfc3339()})).map_err(|_| "REFRESH_FAILED")
}

pub fn status<S, T>(
    directory: &Path,
    store: &S,
    mut transport: T,
) -> Result<(bool, bool), &'static str>
where
    S: CredentialStore,
    T: FnMut(Operation, HeaderMap, Option<Vec<u8>>) -> TransportResult,
{
    let (generation, bytes) =
        coordination::load_session(directory, store).map_err(|_| "CREDENTIAL_UNREADABLE")?;
    let Some(bytes) = bytes else {
        return Ok((false, false));
    };
    let session = parse_session(&bytes)?;
    let mut response = transport(
        Operation::ProfileGet,
        qr_live::app_headers(
            field(&session, "deviceId")?,
            field(&session, "accessToken")?,
        )?,
        None,
    )?;
    if let Some(reason) = crate::network::blocked(&response) {
        return Err(reason);
    }
    let mut did_refresh = false;
    if expired(&response) {
        let mut failure = "REFRESH_FAILED";
        let (_, replacement) =
            coordination::refresh_once(directory, store, generation, |current| {
                refreshed(&mut transport, current).map_err(|reason| {
                    failure = reason;
                })
            })
            .map_err(|error| match error {
                coordination::RefreshError::Storage => "CREDENTIAL_SAVE_FAILED",
                coordination::RefreshError::Refresh => failure,
                _ => "REFRESH_FAILED",
            })?;
        let updated = parse_session(&replacement)?;
        response = transport(
            Operation::ProfileGet,
            qr_live::app_headers(
                field(&updated, "deviceId")?,
                field(&updated, "accessToken")?,
            )?,
            None,
        )?;
        did_refresh = true;
    }
    let body: Value = serde_json::from_slice(&response.body).unwrap_or(Value::Null);
    if let Some(reason) = crate::network::blocked(&response) {
        return Err(reason);
    }
    if expired(&response) {
        return Err("AUTH_EXPIRED");
    }
    if !(200..300).contains(&response.status)
        || body.get("success").and_then(Value::as_bool) == Some(false)
        || body
            .get("code")
            .and_then(Value::as_i64)
            .is_some_and(|code| code != 0 && code != 200)
    {
        return Err("PROFILE_FAILED");
    }
    let uid = body
        .pointer("/data/uid")
        .or_else(|| body.pointer("/data/user/uid"))
        .or_else(|| body.get("uid"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty());
    if uid.is_none() {
        return Err("PROFILE_FAILED");
    }
    Ok((true, did_refresh))
}

#[cfg(test)]
mod tests {
    use super::*;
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
    fn profile_401_refreshes_once_and_retries() {
        let dir = tempfile::tempdir().unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        }
        let store = Store::default();
        let initial = json!({"accessToken":"synthetic-old-access","refreshToken":"synthetic-old-refresh","deviceId":"synthetic-device"});
        coordination::commit(
            dir.path(),
            &store,
            0,
            false,
            &serde_json::to_vec(&initial).unwrap(),
        )
        .unwrap();
        let mut calls = 0;
        let result = status(dir.path(), &store, |op, _, _| {
            calls += 1;
            let (status, body) = match (calls, op) {
                (1, Operation::ProfileGet) => (401, json!({"code":401})),
                (2, Operation::RefreshToken) => (200, json!({"x-jike-access-token":"synthetic-new-access","x-jike-refresh-token":"synthetic-new-refresh"})),
                (3, Operation::ProfileGet) => (200, json!({"data":{"uid":"synthetic-uid"}})),
                _ => panic!("unexpected request"),
            };
            Ok(ApiResponse { status, headers: HeaderMap::new(), body: serde_json::to_vec(&body).unwrap() })
        }).unwrap();
        assert_eq!(result, (true, true));
        let (generation, bytes) = store.load().unwrap().unwrap();
        assert_eq!(generation, 2);
        assert_eq!(
            parse_session(&bytes).unwrap()["accessToken"],
            "synthetic-new-access"
        );
    }
    #[test]
    fn refresh_challenge_is_preserved() {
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
        let mut calls = 0;
        let result = status(dir.path(), &store, |_, _, _| {
            calls += 1;
            let body = if calls == 1 {
                br#"{"code":401}"#.to_vec()
            } else {
                br#"{"message":"slider verification required"}"#.to_vec()
            };
            Ok(ApiResponse {
                status: 401,
                headers: HeaderMap::new(),
                body,
            })
        });
        assert_eq!(result, Err("CHALLENGE_REQUIRED"));
        assert_eq!(calls, 2);
    }

    #[test]
    fn challenge_does_not_trigger_refresh() {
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
        let mut requests = 0;
        let result = status(dir.path(), &store, |_, _, _| {
            requests += 1;
            Ok(ApiResponse {
                status: 401,
                headers: HeaderMap::new(),
                body: br#"{"message":"slider verification required"}"#.to_vec(),
            })
        });
        assert_eq!(result, Err("CHALLENGE_REQUIRED"));
        assert_eq!(requests, 1);
        assert_eq!(store.load().unwrap().unwrap().0, 1);
    }
}
