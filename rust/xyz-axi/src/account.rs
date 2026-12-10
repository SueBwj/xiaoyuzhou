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

fn expired(response: &ApiResponse, write: bool) -> Result<bool, &'static str> {
    if !write {
        if response.status == 401 {
            return Ok(true);
        }
        let value: Value = serde_json::from_slice(&response.body).unwrap_or(Value::Null);
        return Ok(value.get("code").and_then(Value::as_f64) == Some(401.0));
    }
    use serde::de::{Deserialize, Deserializer, MapAccess, Visitor};
    use serde_json::value::RawValue;
    struct Unique(std::collections::BTreeMap<String, Box<RawValue>>);
    impl<'de> Deserialize<'de> for Unique {
        fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
            struct UniqueVisitor;
            impl<'de> Visitor<'de> for UniqueVisitor {
                type Value = Unique;
                fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                    f.write_str("a JSON object with unique keys")
                }
                fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Unique, A::Error> {
                    let mut values = std::collections::BTreeMap::new();
                    while let Some((key, value)) = map.next_entry::<String, Box<RawValue>>()? {
                        if values.insert(key, value).is_some() {
                            return Err(serde::de::Error::custom("duplicate key"));
                        }
                    }
                    Ok(Unique(values))
                }
            }
            deserializer.deserialize_map(UniqueVisitor)
        }
    }
    let object: Unique = match serde_json::from_slice(&response.body) {
        Ok(value) => value,
        Err(_) if response.status == 401 => return Err("AMBIGUOUS_RESPONSE"),
        Err(_) => return Ok(false),
    };
    let token = object.0.get("code").map(|value| value.get());
    let explicit_code = token.is_some_and(|text| {
        text == "401"
            || text
                .strip_prefix("401.")
                .is_some_and(|fraction| !fraction.is_empty() && fraction.bytes().all(|b| b == b'0'))
    });
    let parsed: Value = serde_json::from_slice(&response.body).map_err(|_| "AMBIGUOUS_RESPONSE")?;
    let contradictory = parsed.get("success").and_then(Value::as_bool) == Some(true)
        || parsed.get("data").is_some_and(|data| !data.is_null());
    if response.status == 401 || explicit_code {
        if contradictory
            || (response.status == 401 && token.is_some() && !explicit_code)
            || (explicit_code && response.status != 401 && !(200..300).contains(&response.status))
        {
            return Err("AMBIGUOUS_RESPONSE");
        }
        return Ok(true);
    }
    Ok(false)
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
            .and_then(Value::as_f64)
            .is_some_and(|v| v != 0.0 && v != 200.0)
    {
        return Err("REFRESH_FAILED");
    }
    let (access, refresh) = tokens::pair(&response.headers, &body).map_err(|_| "REFRESH_FAILED")?;
    serde_json::to_vec(&json!({"accessToken": access, "refreshToken": refresh, "deviceId": field(&session, "deviceId").map_err(|_| "REFRESH_FAILED")?, "savedAt": chrono::Utc::now().to_rfc3339()})).map_err(|_| "REFRESH_FAILED")
}

pub fn status<S, T>(directory: &Path, store: &S, transport: T) -> Result<(bool, bool), &'static str>
where
    S: CredentialStore,
    T: FnMut(Operation, HeaderMap, Option<Vec<u8>>) -> TransportResult + Send,
{
    struct BorrowedStore<'a, S>(&'a S);
    impl<S: CredentialStore> CredentialStore for BorrowedStore<'_, S> {
        fn load(&self) -> Result<Option<(u64, Vec<u8>)>, ()> {
            self.0.load()
        }
        fn save(&self, generation: u64, bytes: &[u8]) -> Result<(), ()> {
            self.0.save(generation, bytes)
        }
        fn delete(&self) -> Result<bool, ()> {
            self.0.delete()
        }
    }
    let transport = std::sync::Mutex::new(transport);
    let client = match AccountClient::new(
        directory,
        BorrowedStore(store),
        |operation, _, headers, body| {
            (transport.lock().map_err(|_| "NETWORK_ERROR")?)(operation, headers, body)
        },
    ) {
        Ok(client) => client,
        Err("NOT_LOGGED_IN") => return Ok((false, false)),
        Err(error) => return Err(error),
    };
    let response = client.request_checked(Operation::ProfileGet, None, None)?;
    let body = crate::account_reads::json_response(response).map_err(|_| "PROFILE_FAILED")?;
    let uid = body
        .pointer("/data/uid")
        .or_else(|| body.pointer("/data/user/uid"))
        .or_else(|| body.get("uid"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|uid| !uid.is_empty());
    if uid.is_none() {
        return Err("PROFILE_FAILED");
    }
    let refreshed = client
        .state
        .lock()
        .map_err(|_| "CREDENTIAL_UNREADABLE")?
        .refreshed;
    Ok((true, refreshed))
}

struct ClientState {
    generation: u64,
    session: Vec<u8>,
    refreshed: bool,
    refreshing: bool,
    failure: Option<&'static str>,
}

/// A single invocation shares its refresh budget and terminal authentication state.
pub struct AccountClient<S, T> {
    directory: std::path::PathBuf,
    store: S,
    transport: T,
    state: std::sync::Mutex<ClientState>,
    refreshed_signal: std::sync::Condvar,
}

impl<S, T> AccountClient<S, T>
where
    S: CredentialStore,
    T: Fn(Operation, Option<&str>, HeaderMap, Option<Vec<u8>>) -> TransportResult + Send + Sync,
{
    pub fn new(directory: &Path, store: S, transport: T) -> Result<Self, &'static str> {
        let (generation, session) =
            coordination::load_session(directory, &store).map_err(|_| "CREDENTIAL_UNREADABLE")?;
        let session = session.ok_or("NOT_LOGGED_IN")?;
        parse_session(&session)?;
        Ok(Self {
            directory: directory.to_owned(),
            store,
            transport,
            state: std::sync::Mutex::new(ClientState {
                generation,
                session,
                refreshed: false,
                refreshing: false,
                failure: None,
            }),
            refreshed_signal: std::sync::Condvar::new(),
        })
    }

    fn terminal(&self, reason: Option<&'static str>) -> Result<(), &'static str> {
        let mut state = self.state.lock().map_err(|_| "CREDENTIAL_UNREADABLE")?;
        if state.failure.is_none() {
            state.failure = reason;
            if reason.is_some() {
                self.refreshed_signal.notify_all();
            }
        }
        match state.failure {
            Some(error) => Err(error),
            None => Ok(()),
        }
    }

    fn retry_session(&self, expected: &[u8]) -> Result<Vec<u8>, &'static str> {
        self.terminal(None)?;
        let (_, current) = coordination::load_session(&self.directory, &self.store)
            .map_err(|_| "CREDENTIAL_UNREADABLE")?;
        let Some(current) = current else {
            self.terminal(Some("SESSION_CHANGED"))?;
            unreachable!();
        };
        let expected_id = field(&parse_session(expected)?, "deviceId")?.to_owned();
        let current_id = field(&parse_session(&current)?, "deviceId")?.to_owned();
        if expected_id != current_id {
            self.terminal(Some("SESSION_CHANGED"))?;
        }
        self.terminal(None)?;
        Ok(current)
    }

    pub fn request_checked(
        &self,
        operation: Operation,
        query: Option<&str>,
        body: Option<Vec<u8>>,
    ) -> TransportResult {
        let response = self.request(operation, query, body)?;
        if !(200..300).contains(&response.status) {
            return Err("REQUEST_FAILED");
        }
        let value: Value =
            serde_json::from_slice(&response.body).map_err(|_| "INVALID_RESPONSE")?;
        if !value.is_object() {
            return Err("INVALID_RESPONSE");
        }
        if value.get("success").and_then(Value::as_bool) == Some(false)
            || value
                .get("code")
                .and_then(Value::as_f64)
                .is_some_and(|code| code != 0.0 && code != 200.0)
        {
            return Err("REQUEST_FAILED");
        }
        Ok(response)
    }

    pub fn request(
        &self,
        operation: Operation,
        query: Option<&str>,
        body: Option<Vec<u8>>,
    ) -> TransportResult {
        if !matches!(
            operation,
            Operation::ProfileGet
                | Operation::HistoryList
                | Operation::PlaybackProgressList
                | Operation::UserStatsGet
                | Operation::PlaylistPull
                | Operation::PlaylistPatch
                | Operation::EpisodeGet
                | Operation::PlaybackProgressUpdate
                | Operation::InboxList
                | Operation::TopListGet
                | Operation::EditorPickList
                | Operation::DiscoveryFeedList
                | Operation::CommentPrimaryList
                | Operation::EpisodeTranscriptGet
        ) {
            return Err("INVALID_OPERATION");
        }
        // Validate the endpoint and query before constructing credential-bearing headers.
        operation.url(query).map_err(|_| "INVALID_OPERATION")?;
        let (generation, session) = {
            let state = self.state.lock().map_err(|_| "CREDENTIAL_UNREADABLE")?;
            if let Some(error) = state.failure {
                return Err(error);
            }
            (state.generation, state.session.clone())
        };
        let send = |session: &[u8]| {
            let session = parse_session(session)?;
            let mut headers = qr_live::app_headers(
                field(&session, "deviceId")?,
                field(&session, "accessToken")?,
            )?;
            if matches!(operation, Operation::PlaylistPatch) {
                headers.insert("x-jike-device-name", HeaderValue::from_static("xyz-axi"));
            }
            (self.transport)(operation, query, headers, body.clone())
        };
        let result = send(&session);
        self.terminal(None)?;
        let mut response = result?;
        self.terminal(crate::network::blocked(&response))?;
        if expired(
            &response,
            matches!(
                operation,
                Operation::PlaylistPatch | Operation::PlaybackProgressUpdate
            ),
        )? {
            let mut state = self.state.lock().map_err(|_| "CREDENTIAL_UNREADABLE")?;
            while state.refreshing && state.failure.is_none() {
                state = self
                    .refreshed_signal
                    .wait(state)
                    .map_err(|_| "CREDENTIAL_UNREADABLE")?;
            }
            if let Some(error) = state.failure {
                return Err(error);
            }
            if state.generation == generation {
                if state.refreshed {
                    state.failure = Some("AUTH_EXPIRED");
                    self.refreshed_signal.notify_all();
                    return Err("AUTH_EXPIRED");
                }
                state.refreshed = true;
                state.refreshing = true;
                let previous = state.session.clone();
                drop(state);
                let mut failure = "REFRESH_FAILED";
                let result = coordination::refresh_once(
                    &self.directory,
                    &self.store,
                    generation,
                    |current| {
                        refreshed(
                            &mut |op, headers, body| (self.transport)(op, None, headers, body),
                            current,
                        )
                        .map_err(|reason| {
                            failure = reason;
                        })
                    },
                );
                let mut state = self.state.lock().map_err(|_| "CREDENTIAL_UNREADABLE")?;
                state.refreshing = false;
                if state.failure.is_none() {
                    match result {
                        Ok((next, replacement)) => {
                            let same = parse_session(&previous)
                                .and_then(|s| field(&s, "deviceId").map(str::to_owned))
                                .and_then(|old| {
                                    parse_session(&replacement)
                                        .and_then(|s| field(&s, "deviceId").map(|new| old == new))
                                });
                            match same {
                                Ok(true) => {
                                    state.generation = next;
                                    state.session = replacement;
                                }
                                Ok(false) => state.failure = Some("SESSION_CHANGED"),
                                Err(_) => state.failure = Some("CREDENTIAL_UNREADABLE"),
                            }
                        }
                        Err(error) => {
                            state.failure = Some(match error {
                                coordination::RefreshError::Storage => "CREDENTIAL_SAVE_FAILED",
                                coordination::RefreshError::Refresh => failure,
                                _ => "REFRESH_FAILED",
                            })
                        }
                    }
                }
                self.refreshed_signal.notify_all();
                if let Some(error) = state.failure {
                    return Err(error);
                }
                let replacement = state.session.clone();
                drop(state);
                self.terminal(None)?;
                let current = self.retry_session(&replacement)?;
                let result = send(&current);
                self.terminal(None)?;
                response = result?;
            } else {
                let replacement = state.session.clone();
                drop(state);
                self.terminal(None)?;
                let current = self.retry_session(&replacement)?;
                let result = send(&current);
                self.terminal(None)?;
                response = result?;
            }
            self.terminal(crate::network::blocked(&response))?;
            if expired(
                &response,
                matches!(
                    operation,
                    Operation::PlaylistPatch | Operation::PlaybackProgressUpdate
                ),
            )? {
                self.terminal(Some("AUTH_EXPIRED"))?;
            }
        }
        self.terminal(None)?;
        Ok(response)
    }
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
    fn shared_read_refreshes_once_and_preserves_response() {
        let dir = tempfile::tempdir().unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        }
        let store = Store::default();
        let session = json!({"accessToken":"synthetic-old-access","refreshToken":"synthetic-old-refresh","deviceId":"synthetic-device"});
        coordination::commit(
            dir.path(),
            &store,
            0,
            false,
            &serde_json::to_vec(&session).unwrap(),
        )
        .unwrap();
        let calls = Mutex::new(Vec::new());
        let transport = |operation, _: Option<&str>, headers: HeaderMap, _: Option<Vec<u8>>| {
            calls.lock().unwrap().push(operation);
            let (status, body) = match operation {
                Operation::RefreshToken => (
                    200,
                    json!({"x-jike-access-token":"synthetic-new-access","x-jike-refresh-token":"synthetic-new-refresh"}),
                ),
                Operation::EpisodeGet
                    if headers["x-jike-access-token"] == "synthetic-old-access" =>
                {
                    (401, json!({"code":401}))
                }
                Operation::EpisodeGet => (200, json!({"data":{"eid":"episode-1"}})),
                _ => panic!("unexpected operation"),
            };
            let mut headers = HeaderMap::new();
            headers.insert("x-test", HeaderValue::from_static("retained"));
            Ok(ApiResponse {
                status,
                headers,
                body: serde_json::to_vec(&body).unwrap(),
            })
        };
        let client = AccountClient::new(dir.path(), store, transport).unwrap();
        let response = client
            .request(Operation::EpisodeGet, Some("episode-1"), None)
            .unwrap();
        assert_eq!(response.status, 200);
        assert_eq!(response.headers["x-test"], "retained");
        assert_eq!(
            serde_json::from_slice::<Value>(&response.body).unwrap()["data"]["eid"],
            "episode-1"
        );
        assert_eq!(calls.lock().unwrap().len(), 3);
    }

    #[test]
    fn concurrent_reads_share_one_refresh() {
        let dir = tempfile::tempdir().unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        }
        let store = Store::default();
        let session = json!({"accessToken":"synthetic-old-access","refreshToken":"synthetic-old-refresh","deviceId":"synthetic-device"});
        coordination::commit(
            dir.path(),
            &store,
            0,
            false,
            &serde_json::to_vec(&session).unwrap(),
        )
        .unwrap();
        let arrival = (Mutex::new(0usize), std::sync::Condvar::new());
        let refreshes = std::sync::atomic::AtomicUsize::new(0);
        let transport = |operation, _: Option<&str>, headers: HeaderMap, _: Option<Vec<u8>>| {
            let (status, body) = match operation {
                Operation::RefreshToken => {
                    refreshes.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                    (
                        200,
                        json!({"x-jike-access-token":"synthetic-new-access","x-jike-refresh-token":"synthetic-new-refresh"}),
                    )
                }
                Operation::EpisodeGet
                    if headers["x-jike-access-token"] == "synthetic-old-access" =>
                {
                    let mut count = arrival.0.lock().unwrap();
                    *count += 1;
                    arrival.1.notify_all();
                    let (count, timeout) = arrival
                        .1
                        .wait_timeout_while(count, std::time::Duration::from_secs(5), |count| {
                            *count < 2
                        })
                        .unwrap();
                    assert!(
                        !timeout.timed_out() && *count == 2,
                        "both reads must start concurrently"
                    );
                    (401, json!({"code":401}))
                }
                Operation::EpisodeGet => (200, json!({"data":{"eid":"episode-1"}})),
                _ => panic!("unexpected operation"),
            };
            Ok(ApiResponse {
                status,
                headers: HeaderMap::new(),
                body: serde_json::to_vec(&body).unwrap(),
            })
        };
        let client = AccountClient::new(dir.path(), store, transport).unwrap();
        std::thread::scope(|scope| {
            let first = scope.spawn(|| {
                client
                    .request(Operation::EpisodeGet, Some("episode-1"), None)
                    .unwrap()
                    .status
            });
            let second = scope.spawn(|| {
                client
                    .request(Operation::EpisodeGet, Some("episode-2"), None)
                    .unwrap()
                    .status
            });
            assert_eq!(first.join().unwrap(), 200);
            assert_eq!(second.join().unwrap(), 200);
        });
        assert_eq!(refreshes.load(std::sync::atomic::Ordering::SeqCst), 1);
    }

    #[test]
    fn first_terminal_error_survives_later_concurrent_failure() {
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
        let (started_tx, started_rx) = std::sync::mpsc::channel();
        let (release_tx, release_rx) = std::sync::mpsc::channel();
        let release_rx = Mutex::new(release_rx);
        let client = AccountClient::new(dir.path(), store, |operation, _, _, _| match operation {
            Operation::HistoryList => {
                started_tx.send(()).unwrap();
                release_rx
                    .lock()
                    .unwrap()
                    .recv_timeout(std::time::Duration::from_secs(5))
                    .unwrap();
                Ok(ApiResponse {
                    status: 401,
                    headers: HeaderMap::new(),
                    body: br#"{"code":401}"#.to_vec(),
                })
            }
            Operation::ProfileGet => Ok(ApiResponse {
                status: 403,
                headers: HeaderMap::new(),
                body: br#"{"message":"slider verification required"}"#.to_vec(),
            }),
            _ => panic!("unexpected request"),
        })
        .unwrap();
        std::thread::scope(|scope| {
            let running = scope.spawn(|| client.request(Operation::HistoryList, None, None));
            started_rx
                .recv_timeout(std::time::Duration::from_secs(5))
                .unwrap();
            assert!(matches!(
                client.request(Operation::ProfileGet, None, None),
                Err("CHALLENGE_REQUIRED")
            ));
            release_tx.send(()).unwrap();
            assert!(matches!(running.join().unwrap(), Err("CHALLENGE_REQUIRED")));
            assert!(matches!(
                client.request(Operation::ProfileGet, None, None),
                Err("CHALLENGE_REQUIRED")
            ));
        });
    }

    #[test]
    fn challenge_during_refresh_stops_retry() {
        let dir = tempfile::tempdir().unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        }
        let store = Store::default();
        let session = json!({"accessToken":"synthetic-old-access","refreshToken":"synthetic-old-refresh","deviceId":"synthetic-device"});
        coordination::commit(
            dir.path(),
            &store,
            0,
            false,
            &serde_json::to_vec(&session).unwrap(),
        )
        .unwrap();
        let (started_tx, started_rx) = std::sync::mpsc::channel();
        let (release_tx, release_rx) = std::sync::mpsc::channel();
        let release_rx = Mutex::new(release_rx);
        let calls = Mutex::new(Vec::new());
        let client = AccountClient::new(dir.path(), store, |operation, _, _, _| {
            calls.lock().unwrap().push(format!("{operation:?}"));
            let (status, body) = match operation {
                Operation::EpisodeGet => (401, json!({"code":401})),
                Operation::RefreshToken => {
                    started_tx.send(()).unwrap();
                    release_rx.lock().unwrap().recv_timeout(std::time::Duration::from_secs(5)).unwrap();
                    (200, json!({"x-jike-access-token":"synthetic-new-access","x-jike-refresh-token":"synthetic-new-refresh"}))
                }
                Operation::ProfileGet => (403, json!({"message":"slider verification required"})),
                _ => panic!("unexpected operation"),
            };
            Ok(ApiResponse { status, headers: HeaderMap::new(), body: serde_json::to_vec(&body).unwrap() })
        }).unwrap();
        std::thread::scope(|scope| {
            let first =
                scope.spawn(|| client.request(Operation::EpisodeGet, Some("episode-1"), None));
            started_rx
                .recv_timeout(std::time::Duration::from_secs(5))
                .unwrap();
            assert!(matches!(
                client.request(Operation::ProfileGet, None, None),
                Err("CHALLENGE_REQUIRED")
            ));
            release_tx.send(()).unwrap();
            assert!(matches!(first.join().unwrap(), Err("CHALLENGE_REQUIRED")));
        });
        assert_eq!(
            *calls.lock().unwrap(),
            ["EpisodeGet", "RefreshToken", "ProfileGet"]
        );
    }

    #[test]
    fn replaced_login_is_not_used_for_original_request() {
        let dir = tempfile::tempdir().unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        }
        let store = Store::default();
        let session = json!({"accessToken":"synthetic-old-access","refreshToken":"synthetic-old-refresh","deviceId":"device-before"});
        coordination::commit(
            dir.path(),
            &store,
            0,
            false,
            &serde_json::to_vec(&session).unwrap(),
        )
        .unwrap();
        struct Borrowed<'a>(&'a Store);
        impl CredentialStore for Borrowed<'_> {
            fn load(&self) -> Result<Option<(u64, Vec<u8>)>, ()> {
                self.0.load()
            }
            fn save(&self, generation: u64, bytes: &[u8]) -> Result<(), ()> {
                self.0.save(generation, bytes)
            }
            fn delete(&self) -> Result<bool, ()> {
                self.0.delete()
            }
        }
        let calls = Mutex::new(0);
        let client = AccountClient::new(dir.path(), Borrowed(&store), |operation, _, _, _| {
            *calls.lock().unwrap() += 1;
            assert!(matches!(operation, Operation::EpisodeGet));
            coordination::logout(dir.path(), &store).unwrap();
            let (generation, _) = coordination::snapshot(dir.path(), &store).unwrap();
            let replacement = json!({"accessToken":"synthetic-other-access","refreshToken":"synthetic-other-refresh","deviceId":"device-after"});
            coordination::commit(dir.path(), &store, generation, false, &serde_json::to_vec(&replacement).unwrap()).unwrap();
            Ok(ApiResponse { status: 401, headers: HeaderMap::new(), body: br#"{"code":401}"#.to_vec() })
        }).unwrap();
        assert!(matches!(
            client.request(Operation::EpisodeGet, Some("episode-1"), None),
            Err("SESSION_CHANGED")
        ));
        assert!(matches!(
            client.request(Operation::EpisodeGet, Some("episode-2"), None),
            Err("SESSION_CHANGED")
        ));
        assert_eq!(*calls.lock().unwrap(), 1);
    }

    #[test]
    fn write_explicit_401_refreshes_and_retries_once() {
        let dir = tempfile::tempdir().unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        }
        let store = Store::default();
        let session = json!({"accessToken":"synthetic-old-access","refreshToken":"synthetic-old-refresh","deviceId":"synthetic-device"});
        coordination::commit(
            dir.path(),
            &store,
            0,
            false,
            &serde_json::to_vec(&session).unwrap(),
        )
        .unwrap();
        let calls = Mutex::new(Vec::new());
        let client = AccountClient::new(dir.path(), store, |operation, _, headers: HeaderMap, _: Option<Vec<u8>>| {
            calls.lock().unwrap().push(format!("{operation:?}"));
            let (status, body) = match operation {
                Operation::PlaylistPatch if headers["x-jike-access-token"] == "synthetic-old-access" => (401, json!({"code":401})),
                Operation::RefreshToken => (200, json!({"x-jike-access-token":"synthetic-new-access","x-jike-refresh-token":"synthetic-new-refresh"})),
                Operation::PlaylistPatch => (200, json!({"data":{"kind":"ACK"}})),
                _ => panic!("unexpected request"),
            };
            Ok(ApiResponse { status, headers: HeaderMap::new(), body: serde_json::to_vec(&body).unwrap() })
        }).unwrap();
        assert_eq!(
            client
                .request(Operation::PlaylistPatch, None, Some(b"{}".to_vec()))
                .unwrap()
                .status,
            200
        );
        assert_eq!(
            *calls.lock().unwrap(),
            ["PlaylistPatch", "RefreshToken", "PlaylistPatch"]
        );
    }

    #[test]
    fn progress_service_401_recovers_once_without_replaying_ack() {
        let dir = tempfile::tempdir().unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        }
        let store = Store::default();
        let session = json!({"accessToken":"synthetic-old-access","refreshToken":"synthetic-old-refresh","deviceId":"synthetic-device"});
        coordination::commit(
            dir.path(),
            &store,
            0,
            false,
            &serde_json::to_vec(&session).unwrap(),
        )
        .unwrap();
        let calls = Mutex::new(Vec::new());
        let client = AccountClient::new(dir.path(), store, |operation, _, headers: HeaderMap, _: Option<Vec<u8>>| {
            calls.lock().unwrap().push(format!("{operation:?}"));
            let body = match operation {
                Operation::PlaybackProgressUpdate if headers["x-jike-access-token"] == "synthetic-old-access" => json!({"code":401}),
                Operation::RefreshToken => json!({"x-jike-access-token":"synthetic-new-access","x-jike-refresh-token":"synthetic-new-refresh"}),
                Operation::PlaybackProgressUpdate => json!({"data":{"success":true}}),
                _ => panic!("unexpected request"),
            };
            Ok(ApiResponse { status: 200, headers: HeaderMap::new(), body: serde_json::to_vec(&body).unwrap() })
        }).unwrap();
        assert_eq!(
            client
                .request(
                    Operation::PlaybackProgressUpdate,
                    None,
                    Some(b"{}".to_vec())
                )
                .unwrap()
                .status,
            200
        );
        assert_eq!(
            *calls.lock().unwrap(),
            [
                "PlaybackProgressUpdate",
                "RefreshToken",
                "PlaybackProgressUpdate"
            ]
        );
    }

    #[test]
    fn both_writes_accept_http_and_service_401_once() {
        for operation in [Operation::PlaylistPatch, Operation::PlaybackProgressUpdate] {
            for service_code in [false, true] {
                let dir = tempfile::tempdir().unwrap();
                #[cfg(unix)]
                {
                    use std::os::unix::fs::PermissionsExt;
                    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700))
                        .unwrap();
                }
                let store = Store::default();
                let session = json!({"accessToken":"synthetic-old-access","refreshToken":"synthetic-old-refresh","deviceId":"synthetic-device"});
                coordination::commit(
                    dir.path(),
                    &store,
                    0,
                    false,
                    &serde_json::to_vec(&session).unwrap(),
                )
                .unwrap();
                let calls = Mutex::new(0);
                let client = AccountClient::new(dir.path(), store, |op, _, headers: HeaderMap, _: Option<Vec<u8>>| {
                    *calls.lock().unwrap() += 1;
                    let (status, body) = if matches!(op, Operation::RefreshToken) {
                        (200, json!({"x-jike-access-token":"synthetic-new-access","x-jike-refresh-token":"synthetic-new-refresh"}))
                    } else if headers["x-jike-access-token"] == "synthetic-old-access" {
                        (if service_code { 200 } else { 401 }, json!({"code":401}))
                    } else { (200, json!({"data":{"kind":"ACK"}})) };
                    Ok(ApiResponse { status, headers: HeaderMap::new(), body: serde_json::to_vec(&body).unwrap() })
                }).unwrap();
                assert_eq!(
                    client
                        .request(operation, None, Some(b"{}".to_vec()))
                        .unwrap()
                        .status,
                    200
                );
                assert_eq!(*calls.lock().unwrap(), 3);
            }
        }
    }

    #[test]
    fn write_retries_only_unambiguous_integral_401() {
        for (status, body, retry) in [
            (200, br#"{"code":401.0}"#.as_slice(), true),
            (200, br#"{"code":401.1}"#.as_slice(), false),
            (200, br#"{"code":"401"}"#.as_slice(), false),
            (200, br#"{"code":401.0000000000000001}"#.as_slice(), false),
            (
                200,
                br#"{"code":401,"data":{"kind":"ACK"}}"#.as_slice(),
                false,
            ),
            (503, br#"{"code":401}"#.as_slice(), false),
            (401, br#"{"code":401.1}"#.as_slice(), false),
            (401, b"not json".as_slice(), false),
            (200, br#"{"code":401,"code":0}"#.as_slice(), false),
        ] {
            let dir = tempfile::tempdir().unwrap();
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700))
                    .unwrap();
            }
            let store = Store::default();
            let session = json!({"accessToken":"synthetic-old-access","refreshToken":"synthetic-old-refresh","deviceId":"synthetic-device"});
            coordination::commit(
                dir.path(),
                &store,
                0,
                false,
                &serde_json::to_vec(&session).unwrap(),
            )
            .unwrap();
            let calls = Mutex::new(0);
            let client = AccountClient::new(dir.path(), store, |operation, _, headers: HeaderMap, _: Option<Vec<u8>>| {
                *calls.lock().unwrap() += 1;
                if matches!(operation, Operation::RefreshToken) {
                    return Ok(ApiResponse { status: 200, headers: HeaderMap::new(), body: br#"{"x-jike-access-token":"synthetic-new-access","x-jike-refresh-token":"synthetic-new-refresh"}"#.to_vec() });
                }
                if headers["x-jike-access-token"] == "synthetic-new-access" {
                    return Ok(ApiResponse { status: 200, headers: HeaderMap::new(), body: br#"{"data":{"kind":"ACK"}}"#.to_vec() });
                }
                Ok(ApiResponse { status, headers: HeaderMap::new(), body: body.to_vec() })
            }).unwrap();
            let outcome = client.request(Operation::PlaylistPatch, None, Some(b"{}".to_vec()));
            if retry {
                assert_eq!(outcome.unwrap().status, 200);
            }
            assert_eq!(
                *calls.lock().unwrap(),
                if retry { 3 } else { 1 },
                "status {status}, body {:?}",
                body
            );
        }
    }

    #[test]
    fn ambiguous_write_failure_is_not_replayed() {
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
            |_: Operation, _: Option<&str>, _: HeaderMap, _: Option<Vec<u8>>| {
                *calls.lock().unwrap() += 1;
                Err("NETWORK_ERROR")
            },
        )
        .unwrap();
        assert!(matches!(
            client.request(
                Operation::PlaybackProgressUpdate,
                None,
                Some(b"{}".to_vec())
            ),
            Err("NETWORK_ERROR")
        ));
        assert_eq!(*calls.lock().unwrap(), 1);
    }

    #[test]
    fn write_conflict_preserves_status_headers_and_body() {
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
        let client =
            AccountClient::new(dir.path(), store, |_, _, request_headers: HeaderMap, _| {
                assert_eq!(request_headers["x-jike-device-name"], "xyz-axi");
                let mut headers = HeaderMap::new();
                headers.insert("x-revision", HeaderValue::from_static("next"));
                Ok(ApiResponse {
                    status: 409,
                    headers,
                    body: br#"{"action":"FIX"}"#.to_vec(),
                })
            })
            .unwrap();
        let response = client
            .request(Operation::PlaylistPatch, None, Some(b"{}".to_vec()))
            .unwrap();
        assert_eq!(response.status, 409);
        assert_eq!(response.headers["x-revision"], "next");
        assert_eq!(response.body, br#"{"action":"FIX"}"#);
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
