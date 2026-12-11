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

fn exact_service_401(text: &str) -> bool {
    let (mantissa, exponent) = match text.find(['e', 'E']) {
        Some(index) => match text[index + 1..].parse::<i32>() {
            Ok(exp) => (&text[..index], exp),
            Err(_) => return false,
        },
        None => (text, 0),
    };
    if mantissa.starts_with('-') {
        return false;
    }
    let fraction = mantissa.split_once('.').map_or(0, |(_, tail)| tail.len());
    let digits: String = mantissa.chars().filter(|c| *c != '.').collect();
    if digits.is_empty() || !digits.bytes().all(|b| b.is_ascii_digit()) {
        return false;
    }
    let trimmed = digits.trim_start_matches('0');
    let significant = trimmed.trim_end_matches('0');
    let trailing = trimmed.len() - significant.len();
    significant == "401" && i64::from(exponent) - fraction as i64 + trailing as i64 == 0
}

fn integral_service_code(text: &str) -> bool {
    let (mantissa, exponent) = match text.find(['e', 'E']) {
        Some(index) => match text[index + 1..].parse::<i32>() {
            Ok(exponent) => (&text[..index], exponent),
            Err(_) => return false,
        },
        None => (text, 0),
    };
    let fraction = mantissa.split_once('.').map_or(0, |(_, tail)| tail.len());
    let digits: String = mantissa.chars().filter(|c| c.is_ascii_digit()).collect();
    if digits.is_empty() {
        return false;
    }
    if digits.bytes().all(|b| b == b'0') {
        return true;
    }
    let required = i64::try_from(fraction).unwrap_or(i64::MAX) - i64::from(exponent);
    required <= 0
        || usize::try_from(required).ok().is_some_and(|n| {
            n <= digits.len()
                && digits.as_bytes()[digits.len() - n..]
                    .iter()
                    .all(|b| *b == b'0')
        })
}

struct ParsedBody {
    value: Result<Value, &'static str>,
    explicit_401: bool,
    terminal: Option<&'static str>,
    empty: bool,
    null: bool,
}

fn interpret_response_body(bytes: &[u8]) -> ParsedBody {
    use serde::de::{Deserialize, Deserializer, MapAccess, Visitor};
    use serde_json::value::RawValue;
    struct Envelope {
        value: serde_json::Map<String, Value>,
        invalid: bool,
        explicit_401: bool,
        terminal: Option<&'static str>,
    }
    impl<'de> Deserialize<'de> for Envelope {
        fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
            struct EnvelopeVisitor;
            impl<'de> Visitor<'de> for EnvelopeVisitor {
                type Value = Envelope;
                fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                    f.write_str("a JSON response object")
                }
                fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Envelope, A::Error> {
                    let mut value = serde_json::Map::new();
                    let mut invalid = false;
                    let mut explicit_401 = false;
                    let mut terminal = None;
                    while let Some((key, raw)) = map.next_entry::<String, &RawValue>()? {
                        let decoded: Value = match serde_json::from_str(raw.get()) {
                            Ok(value) => value,
                            Err(_) => {
                                invalid = true;
                                continue;
                            }
                        };
                        let integral = key != "code"
                            || !decoded.is_number()
                            || integral_service_code(raw.get());
                        if !integral {
                            invalid = true;
                        }
                        if key == "code" && decoded.is_number() && exact_service_401(raw.get()) {
                            explicit_401 = true;
                        }
                        let candidate = if integral
                            && matches!(
                                key.as_str(),
                                "code" | "error" | "type" | "reason" | "message" | "msg" | "toast"
                            ) {
                            let mut single = serde_json::Map::new();
                            single.insert(key.clone(), decoded);
                            let mut single = Value::Object(single);
                            let candidate = crate::network::blocked_with_body(200, &single);
                            let decoded = single.as_object_mut().unwrap().remove(&key).unwrap();
                            (candidate, decoded)
                        } else {
                            (None, decoded)
                        };
                        if candidate.0 == Some("CHALLENGE_REQUIRED") || terminal.is_none() {
                            terminal = candidate.0;
                        }
                        if value.insert(key, candidate.1).is_some() {
                            invalid = true;
                        }
                    }
                    Ok(Envelope {
                        value,
                        invalid,
                        explicit_401,
                        terminal,
                    })
                }
            }
            deserializer.deserialize_map(EnvelopeVisitor)
        }
    }
    match serde_json::from_slice::<Envelope>(bytes) {
        Ok(parsed) => ParsedBody {
            value: if parsed.invalid {
                Err("INVALID_RESPONSE")
            } else {
                Ok(Value::Object(parsed.value))
            },
            explicit_401: parsed.explicit_401,
            terminal: parsed.terminal,
            empty: false,
            null: false,
        },
        Err(_) => ParsedBody {
            value: Err("INVALID_RESPONSE"),
            explicit_401: false,
            terminal: None,
            empty: bytes.is_empty(),
            null: std::str::from_utf8(bytes)
                .is_ok_and(|body| body.trim_matches([' ', '\t', '\n', '\r']) == "null"),
        },
    }
}

#[cfg(test)]
pub fn parse_response_body(bytes: &[u8]) -> Result<Value, &'static str> {
    interpret_response_body(bytes).value
}

fn terminal_reason(status: u16, body: &ParsedBody) -> Option<&'static str> {
    body.terminal.or(if status == 403 {
        Some("FORBIDDEN")
    } else {
        None
    })
}

fn expired(status: u16, body: &ParsedBody, write: bool) -> Result<bool, &'static str> {
    if status == 409 && write {
        return Ok(false);
    }
    if !write && status == 401 && body.empty {
        return Ok(true);
    }
    let parsed = body.value.as_ref().map_err(|_| {
        if write {
            "AMBIGUOUS_RESPONSE"
        } else {
            "INVALID_RESPONSE"
        }
    })?;
    let token = parsed.get("code");
    if !status_fields_valid(parsed) {
        return Err(if write {
            "AMBIGUOUS_RESPONSE"
        } else {
            "INVALID_RESPONSE"
        });
    }
    if !write {
        return Ok(status == 401 || body.explicit_401);
    }
    let contradictory = parsed.get("success").and_then(Value::as_bool) == Some(true)
        || parsed.get("data").is_some_and(|data| !data.is_null());
    if status == 401 || body.explicit_401 {
        if contradictory
            || (status == 401 && token.is_some() && !body.explicit_401)
            || (body.explicit_401 && status != 401 && !(200..300).contains(&status))
        {
            return Err("AMBIGUOUS_RESPONSE");
        }
        return Ok(true);
    }
    if (200..300).contains(&status) && service_failed(parsed) {
        return Err("REQUEST_FAILED");
    }
    Ok(false)
}

pub fn status_fields_valid(value: &Value) -> bool {
    value
        .get("success")
        .is_none_or(|v| v.is_null() || v.is_boolean())
        && value
            .get("code")
            .is_none_or(|v| v.is_null() || v.is_number())
}

pub fn service_failed(value: &Value) -> bool {
    value.get("success").and_then(Value::as_bool) == Some(false)
        || value
            .get("code")
            .and_then(Value::as_f64)
            .is_some_and(|code| code != 0.0 && code != 200.0)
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
    let parsed = interpret_response_body(&response.body);
    if let Some(reason) = terminal_reason(response.status, &parsed) {
        return Err(reason);
    }
    if !(200..300).contains(&response.status) {
        return Err("REFRESH_FAILED");
    }
    let body = if parsed.empty {
        Value::Null
    } else {
        parsed.value.map_err(|_| "REFRESH_FAILED")?
    };
    if (!body.is_null() && (!body.is_object() || !status_fields_valid(&body)))
        || service_failed(&body)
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
    let body = client
        .request_json(Operation::ProfileGet, None, None)
        .map_err(|error| match error {
            "REQUEST_FAILED" | "INVALID_RESPONSE" => "PROFILE_FAILED",
            other => other,
        })?;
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
    read_only: bool,
    session_reads: Option<std::sync::Mutex<u8>>,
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
            read_only: false,
            session_reads: None,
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

    #[cfg(test)]
    fn without_remote_mutations(mut self) -> Self {
        self.read_only = true;
        self
    }

    pub fn for_session_home(mut self) -> Self {
        self.read_only = true;
        self.session_reads = Some(std::sync::Mutex::new(0));
        self
    }

    pub fn was_refreshed(&self) -> Result<bool, &'static str> {
        self.state
            .lock()
            .map(|state| state.refreshed)
            .map_err(|_| "CREDENTIAL_UNREADABLE")
    }

    pub(crate) fn terminal(&self, reason: Option<&'static str>) -> Result<(), &'static str> {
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

    fn retry_send(
        &self,
        expected: &[u8],
        send: impl FnOnce(&[u8]) -> TransportResult,
        write: bool,
    ) -> Result<(ApiResponse, ParsedBody), &'static str> {
        let send_current = |current: Option<Vec<u8>>| {
            self.terminal(None)?;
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
            let result = send(&current);
            self.terminal(None)?;
            let response = result?;
            let parsed = interpret_response_body(&response.body);
            self.terminal(terminal_reason(response.status, &parsed))?;
            if expired(response.status, &parsed, write)? {
                self.terminal(Some("AUTH_EXPIRED"))?;
            }
            Ok((response, parsed))
        };
        coordination::with_session(&self.directory, &self.store, send_current)
            .map_err(|_| "CREDENTIAL_UNREADABLE")?
    }

    pub fn request_json(
        &self,
        operation: Operation,
        query: Option<&str>,
        body: Option<Vec<u8>>,
    ) -> Result<Value, &'static str> {
        let (response, parsed) = self.request_interpreted(operation, query, body)?;
        crate::account_reads::checked_response(response.status, parsed)
    }

    #[allow(dead_code)]
    pub fn request_checked(
        &self,
        operation: Operation,
        query: Option<&str>,
        body: Option<Vec<u8>>,
    ) -> TransportResult {
        let (response, parsed) = self.request_interpreted(operation, query, body)?;
        crate::account_reads::checked_response(response.status, parsed)?;
        Ok(response)
    }

    pub fn request_write_path(
        &self,
        operation: Operation,
        query: Option<&str>,
        body: Option<Vec<u8>>,
    ) -> Result<crate::writes::Response, &'static str> {
        let (response, parsed) = self.request_interpreted(operation, query, body)?;
        let value = if matches!(operation, Operation::PlaylistPatch) && response.status == 409 {
            parsed.map_err(|_| "MUTATION_UNCONFIRMED")?
        } else {
            crate::account_reads::checked_response(response.status, parsed)?
        };
        Ok(crate::writes::Response {
            status: response.status,
            body: value,
        })
    }

    #[allow(dead_code)]
    pub fn request(
        &self,
        operation: Operation,
        query: Option<&str>,
        body: Option<Vec<u8>>,
    ) -> TransportResult {
        self.request_interpreted(operation, query, body)
            .map(|(response, _)| response)
    }

    fn request_interpreted(
        &self,
        operation: Operation,
        query: Option<&str>,
        body: Option<Vec<u8>>,
    ) -> Result<(ApiResponse, Result<Value, &'static str>), &'static str> {
        let is_write = match operation {
            Operation::ProfileGet
            | Operation::HistoryList
            | Operation::PlaybackProgressList
            | Operation::UserStatsGet
            | Operation::PlaylistPull
            | Operation::EpisodeGet
            | Operation::InboxList
            | Operation::TopListGet
            | Operation::EditorPickList
            | Operation::DiscoveryFeedList
            | Operation::CommentPrimaryList
            | Operation::EpisodeTranscriptGet => false,
            Operation::PlaylistPatch | Operation::PlaybackProgressUpdate => true,
            Operation::QrCreate
            | Operation::QrPoll
            | Operation::WebGetMe
            | Operation::RefreshToken => {
                return Err("INVALID_OPERATION");
            }
        };
        if self.read_only && is_write {
            return Err("READ_ONLY_SESSION");
        }
        if let Some(reads) = &self.session_reads {
            let bit = match operation {
                Operation::ProfileGet => 1,
                Operation::UserStatsGet => 2,
                Operation::PlaylistPull => 4,
                Operation::HistoryList => 8,
                Operation::PlaybackProgressList => 16,
                _ => return Err("READ_ONLY_SESSION"),
            };
            let mut attempted = reads.lock().map_err(|_| "READ_ONLY_SESSION")?;
            if *attempted & bit != 0 {
                return Err("READ_ONLY_SESSION");
            }
            *attempted |= bit;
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
        let initial = parse_session(&session)?;
        let mut headers = qr_live::app_headers(
            field(&initial, "deviceId")?,
            field(&initial, "accessToken")?,
        )?;
        if matches!(operation, Operation::PlaylistPatch) {
            headers.insert("x-jike-device-name", HeaderValue::from_static("xyz-axi"));
        }
        let send = |session: &[u8]| {
            let session = parse_session(session)?;
            let mut headers = headers.clone();
            headers.insert(
                "x-jike-access-token",
                HeaderValue::from_str(field(&session, "accessToken")?)
                    .map_err(|_| "CREDENTIAL_UNREADABLE")?,
            );
            (self.transport)(operation, query, headers, body.clone())
        };
        let result = send(&session);
        self.terminal(None)?;
        let mut response = result?;
        let mut parsed = interpret_response_body(&response.body);
        self.terminal(terminal_reason(response.status, &parsed))?;
        if expired(response.status, &parsed, is_write)? {
            if self.read_only {
                self.terminal(Some("AUTH_EXPIRED"))?;
            }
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
                let result = coordination::refresh_once_guarded(
                    &self.directory,
                    &self.store,
                    generation,
                    || self.terminal(None).map_err(|_| ()),
                    |current| {
                        let mut sent = false;
                        let result = refreshed(
                            &mut |op, headers, body| {
                                self.terminal(None)?;
                                sent = true;
                                (self.transport)(op, None, headers, body)
                            },
                            current,
                        );
                        result.map_err(|reason| {
                            failure = reason;
                            if sent {
                                coordination::RefreshDispatchError::Sent
                            } else {
                                coordination::RefreshDispatchError::NotSent
                            }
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
                (response, parsed) = self.retry_send(
                    &replacement,
                    send,
                    matches!(
                        operation,
                        Operation::PlaylistPatch | Operation::PlaybackProgressUpdate
                    ),
                )?;
            } else {
                let replacement = state.session.clone();
                drop(state);
                (response, parsed) = self.retry_send(
                    &replacement,
                    send,
                    matches!(
                        operation,
                        Operation::PlaylistPatch | Operation::PlaybackProgressUpdate
                    ),
                )?;
            }
        }
        self.terminal(None)?;
        if matches!(operation, Operation::PlaylistPatch)
            && response.status == 409
            && (parsed.empty || parsed.null)
        {
            parsed.value = Ok(Value::Null);
        }
        Ok((response, parsed.value))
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
    fn approved_session_reads_do_not_refresh_or_send_writes() {
        let dir = tempfile::tempdir().unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        }
        let store = Store::default();
        let session = json!({"accessToken":"fixture-access","refreshToken":"fixture-refresh","deviceId":"fixture-device"});
        coordination::commit(
            dir.path(),
            &store,
            0,
            false,
            &serde_json::to_vec(&session).unwrap(),
        )
        .unwrap();
        let calls = Mutex::new(Vec::new());
        let transport = |operation, _: Option<&str>, _: HeaderMap, _: Option<Vec<u8>>| {
            calls.lock().unwrap().push(operation);
            Ok(ApiResponse {
                status: 401,
                headers: HeaderMap::new(),
                body: br#"{"code":401}"#.to_vec(),
            })
        };
        let client = AccountClient::new(dir.path(), store, transport)
            .unwrap()
            .without_remote_mutations();
        for operation in [Operation::PlaylistPatch, Operation::PlaybackProgressUpdate] {
            assert_eq!(
                client
                    .request_write_path(operation, None, None)
                    .err()
                    .unwrap(),
                "READ_ONLY_SESSION"
            );
        }
        assert_eq!(
            client
                .request_json(Operation::EpisodeGet, Some("episode123"), None)
                .unwrap_err(),
            "AUTH_EXPIRED"
        );
        assert!(matches!(
            calls.lock().unwrap().as_slice(),
            [Operation::EpisodeGet]
        ));
        assert!(!client.was_refreshed().unwrap());
    }

    #[test]
    fn approved_session_home_limits_operations_and_repeated_reads() {
        let dir = tempfile::tempdir().unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        }
        let store = Store::default();
        let session = json!({"accessToken":"fixture-access","refreshToken":"fixture-refresh","deviceId":"fixture-device"});
        coordination::commit(
            dir.path(),
            &store,
            0,
            false,
            &serde_json::to_vec(&session).unwrap(),
        )
        .unwrap();
        let calls = Mutex::new(Vec::new());
        let transport = |operation, _: Option<&str>, _: HeaderMap, _: Option<Vec<u8>>| {
            calls.lock().unwrap().push(operation);
            Ok(ApiResponse {
                status: 200,
                headers: HeaderMap::new(),
                body: br#"{"data":{}}"#.to_vec(),
            })
        };
        let client = AccountClient::new(dir.path(), store, transport)
            .unwrap()
            .for_session_home();
        for (operation, query) in [
            (Operation::ProfileGet, None),
            (Operation::UserStatsGet, Some("user-a")),
            (Operation::PlaylistPull, None),
            (Operation::HistoryList, None),
            (Operation::PlaybackProgressList, None),
        ] {
            assert!(client.request(operation, query, None).is_ok());
            assert_eq!(
                client.request(operation, query, None).err(),
                Some("READ_ONLY_SESSION")
            );
        }
        for operation in [
            Operation::EpisodeGet,
            Operation::InboxList,
            Operation::PlaylistPatch,
            Operation::PlaybackProgressUpdate,
        ] {
            assert_eq!(
                client.request(operation, None, None).err(),
                Some("READ_ONLY_SESSION")
            );
        }
        assert!(matches!(
            calls.lock().unwrap().as_slice(),
            [
                Operation::ProfileGet,
                Operation::UserStatsGet,
                Operation::PlaylistPull,
                Operation::HistoryList,
                Operation::PlaybackProgressList
            ]
        ));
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
                status: 200,
                headers: HeaderMap::new(),
                body: br#"{"message":"slider verification required","message":"other"}"#.to_vec(),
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
    fn approved_latched_terminal_cancels_refresh_waiting_for_session_lock() {
        use std::sync::mpsc;
        use std::time::{Duration, Instant};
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
        let (sent_tx, sent_rx) = mpsc::channel();
        let refreshes = std::sync::atomic::AtomicUsize::new(0);
        let client = AccountClient::new(dir.path(), store, |operation, _, _, _| {
            let (status, body) = if matches!(operation, Operation::HistoryList) {
                sent_tx.send(()).unwrap();
                (401, br#"{"code":401}"#.to_vec())
            } else {
                refreshes.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                (
                    200,
                    br#"{"x-jike-access-token":"new-access","x-jike-refresh-token":"new-refresh"}"#
                        .to_vec(),
                )
            };
            Ok(ApiResponse {
                status,
                headers: HeaderMap::new(),
                body,
            })
        })
        .unwrap();
        std::thread::scope(|scope| {
            let request = coordination::with_session(dir.path(), &client.store, |_| {
                let request = scope.spawn(|| client.request(Operation::HistoryList, None, None));
                sent_rx.recv_timeout(Duration::from_secs(2)).unwrap();
                let deadline = Instant::now() + Duration::from_secs(2);
                while !client.state.lock().unwrap().refreshing {
                    assert!(Instant::now() < deadline, "refresh did not reach lock");
                    std::thread::yield_now();
                }
                assert_eq!(
                    client.terminal(Some("CHALLENGE_REQUIRED")),
                    Err("CHALLENGE_REQUIRED")
                );
                request
            })
            .unwrap();
            assert!(matches!(request.join().unwrap(), Err("CHALLENGE_REQUIRED")));
        });
        assert_eq!(refreshes.load(std::sync::atomic::Ordering::SeqCst), 0);
        assert!(
            coordination::refresh_once(dir.path(), &client.store, 1, |old| Ok(old.to_vec()))
                .is_ok()
        );
    }

    #[test]
    fn approved_retry_terminal_is_latched_before_next_retry() {
        use std::sync::atomic::{AtomicUsize, Ordering};
        use std::sync::mpsc;
        use std::time::Duration;
        let dir = tempfile::tempdir().unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        }
        let store = Store::default();
        let session = serde_json::to_vec(
            &json!({"accessToken":"access","refreshToken":"refresh","deviceId":"device-a"}),
        )
        .unwrap();
        coordination::commit(dir.path(), &store, 0, false, &session).unwrap();
        let client = AccountClient::new(dir.path(), store, |_, _, _, _| {
            panic!("unexpected transport")
        })
        .unwrap();
        let (started_tx, started_rx) = mpsc::channel();
        let (release_tx, release_rx) = mpsc::channel();
        let attempts = AtomicUsize::new(0);
        let (second_started_tx, second_started_rx) = mpsc::channel();
        let release_rx = Mutex::new(release_rx);
        std::thread::scope(|scope| {
            let first = scope.spawn(|| {
                client.retry_send(
                    &session,
                    |_| {
                        started_tx.send(()).unwrap();
                        release_rx
                            .lock()
                            .unwrap()
                            .recv_timeout(Duration::from_secs(2))
                            .unwrap();
                        Ok(ApiResponse {
                            status: 403,
                            headers: HeaderMap::new(),
                            body: b"{}".to_vec(),
                        })
                    },
                    false,
                )
            });
            started_rx.recv_timeout(Duration::from_secs(2)).unwrap();
            let second = scope.spawn(|| {
                second_started_tx.send(()).unwrap();
                client.retry_send(
                    &session,
                    |_| {
                        attempts.fetch_add(1, Ordering::SeqCst);
                        Ok(ApiResponse {
                            status: 200,
                            headers: HeaderMap::new(),
                            body: b"{}".to_vec(),
                        })
                    },
                    true,
                )
            });
            second_started_rx
                .recv_timeout(Duration::from_secs(2))
                .unwrap();
            release_tx.send(()).unwrap();
            let second_result = second.join().unwrap();
            let first_result = first.join().unwrap();
            assert_eq!(attempts.load(Ordering::SeqCst), 0);
            assert!(matches!(second_result, Err("FORBIDDEN")));
            assert!(matches!(first_result, Err("FORBIDDEN")));
        });
    }

    #[test]
    fn approved_terminal_classification_is_order_independent_and_exact() {
        for text in [
            r#"{"code":403,"message":"captcha required"}"#,
            r#"{"message":"captcha required","code":403}"#,
            r#"{"code":403,"code":1003}"#,
        ] {
            let parsed = interpret_response_body(text.as_bytes());
            assert_eq!(
                terminal_reason(200, &parsed),
                Some("CHALLENGE_REQUIRED"),
                "{text}"
            );
        }
        for text in [
            r#"{"code":403.00000000000000001}"#,
            r#"{"code":1003.00000000000000001}"#,
        ] {
            let parsed = interpret_response_body(text.as_bytes());
            assert_eq!(terminal_reason(200, &parsed), None, "{text}");
            assert!(parsed.value.is_err());
        }
    }

    #[test]
    fn approved_response_rejects_spoofed_and_ambiguous_service_codes() {
        for text in [
            r#"{"code":{"$serde_json::private::Number":"401"}}"#,
            r#"{"code":"401"}"#,
            r#"{"code":401,"code":0}"#,
            r#"{"code":200.00000000000000001}"#,
        ] {
            let body = interpret_response_body(text.as_bytes());
            assert!(expired(200, &body, true).is_err(), "{text}");
        }
        for text in [
            r#"{"code":401,"message":"captcha required","code":0}"#,
            r#"{"error":"challenge","error":"other"}"#,
            r#"{"message":"captcha required","other":1e999,"other":0}"#,
        ] {
            let body = interpret_response_body(text.as_bytes());
            assert_eq!(body.terminal, Some("CHALLENGE_REQUIRED"));
            assert!(expired(401, &body, false).is_err());
        }
        let empty = interpret_response_body(b"");
        assert_eq!(expired(401, &empty, false), Ok(true));
        let exact = interpret_response_body(br#"{"code":4.0100e2}"#);
        assert_eq!(expired(200, &exact, true), Ok(true));
    }

    #[test]
    fn approved_read_and_write_retries_order_logout_after_send() {
        use std::sync::{Arc, mpsc};
        use std::time::Duration;
        #[derive(Clone)]
        struct Shared(Arc<Store>);
        impl CredentialStore for Shared {
            fn load(&self) -> Result<Option<(u64, Vec<u8>)>, ()> {
                self.0.load()
            }
            fn save(&self, generation: u64, value: &[u8]) -> Result<(), ()> {
                self.0.save(generation, value)
            }
            fn delete(&self) -> Result<bool, ()> {
                self.0.delete()
            }
        }
        for operation in [Operation::EpisodeGet, Operation::PlaylistPatch] {
            let dir = tempfile::tempdir().unwrap();
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700))
                    .unwrap();
            }
            let store = Shared(Arc::new(Store::default()));
            let session = json!({"accessToken":"old-access","refreshToken":"old-refresh","deviceId":"device-a"});
            coordination::commit(
                dir.path(),
                &store,
                0,
                false,
                &serde_json::to_vec(&session).unwrap(),
            )
            .unwrap();
            let (started_tx, started_rx) = mpsc::channel();
            let (release_tx, release_rx) = mpsc::channel();
            let release_rx = Mutex::new(release_rx);
            let client = AccountClient::new(dir.path(), store.clone(), |op, _, headers: HeaderMap, _| {
            let body = match op {
                Operation::PlaylistPatch | Operation::EpisodeGet if headers["x-jike-access-token"] == "old-access" => json!({"code":401}),
                Operation::RefreshToken => json!({"x-jike-access-token":"new-access","x-jike-refresh-token":"new-refresh"}),
                Operation::PlaylistPatch | Operation::EpisodeGet => { started_tx.send(()).unwrap(); release_rx.lock().unwrap().recv_timeout(Duration::from_secs(2)).map_err(|_| "NETWORK_ERROR")?; json!({"data":{"kind":"ACK"}}) },
                _ => panic!("unexpected operation"),
            };
            Ok(ApiResponse { status: 200, headers: HeaderMap::new(), body: serde_json::to_vec(&body).unwrap() })
        }).unwrap();
            std::thread::scope(|scope| {
                let writer = scope.spawn(|| {
                    client.request(
                        operation,
                        if matches!(operation, Operation::EpisodeGet) {
                            Some("episode-1")
                        } else {
                            None
                        },
                        if matches!(operation, Operation::PlaylistPatch) {
                            Some(b"{}".to_vec())
                        } else {
                            None
                        },
                    )
                });
                started_rx.recv_timeout(Duration::from_secs(2)).unwrap();
                let (attempt_tx, attempt_rx) = mpsc::channel();
                let (done_tx, done_rx) = mpsc::channel();
                let logout_dir = dir.path();
                let logout_store = &store;
                let logout = scope.spawn(move || {
                    attempt_tx.send(()).unwrap();
                    done_tx
                        .send(coordination::logout(logout_dir, logout_store))
                        .unwrap();
                });
                attempt_rx.recv_timeout(Duration::from_secs(2)).unwrap();
                assert!(matches!(
                    done_rx.recv_timeout(Duration::from_millis(100)),
                    Err(mpsc::RecvTimeoutError::Timeout)
                ));
                release_tx.send(()).unwrap();
                assert_eq!(writer.join().unwrap().unwrap().status, 200);
                assert!(
                    done_rx
                        .recv_timeout(Duration::from_secs(2))
                        .unwrap()
                        .unwrap()
                );
                logout.join().unwrap();
            });
        }
    }

    #[test]
    fn replacement_after_refresh_is_not_replayed() {
        use std::sync::atomic::{AtomicUsize, Ordering};
        struct Switching {
            inner: Store,
            loads: AtomicUsize,
        }
        impl CredentialStore for Switching {
            fn load(&self) -> Result<Option<(u64, Vec<u8>)>, ()> {
                let loaded = self.inner.load()?;
                if self.loads.fetch_add(1, Ordering::SeqCst) >= 2 {
                    Ok(loaded.map(|(generation, _)| (generation, serde_json::to_vec(&json!({"accessToken":"other-access","refreshToken":"other-refresh","deviceId":"other-device"})).unwrap())))
                } else {
                    Ok(loaded)
                }
            }
            fn save(&self, generation: u64, bytes: &[u8]) -> Result<(), ()> {
                self.inner.save(generation, bytes)
            }
            fn delete(&self) -> Result<bool, ()> {
                self.inner.delete()
            }
        }
        let dir = tempfile::tempdir().unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        }
        let store = Switching {
            inner: Store::default(),
            loads: AtomicUsize::new(0),
        };
        let session = json!({"accessToken":"old-access","refreshToken":"old-refresh","deviceId":"original-device"});
        coordination::commit(
            dir.path(),
            &store,
            0,
            false,
            &serde_json::to_vec(&session).unwrap(),
        )
        .unwrap();
        store.loads.store(0, Ordering::SeqCst);
        let calls = Mutex::new(Vec::new());
        let client = AccountClient::new(dir.path(), store, |operation, _, _: HeaderMap, _: Option<Vec<u8>>| {
            calls.lock().unwrap().push(format!("{operation:?}"));
            let body = match operation {
                Operation::PlaylistPatch => json!({"code":401}),
                Operation::RefreshToken => json!({"x-jike-access-token":"new-access","x-jike-refresh-token":"new-refresh"}),
                _ => panic!("unexpected operation"),
            };
            Ok(ApiResponse { status: 200, headers: HeaderMap::new(), body: serde_json::to_vec(&body).unwrap() })
        }).unwrap();
        assert!(matches!(
            client.request(Operation::PlaylistPatch, None, Some(b"{}".to_vec())),
            Err("SESSION_CHANGED")
        ));
        assert_eq!(*calls.lock().unwrap(), ["PlaylistPatch", "RefreshToken"]);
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
                let payload = match operation {
                    Operation::PlaylistPatch => br#"{"id":"request-1","base":"revision-1","ops":[{"action":"add","item":"ep-a","pos":0}]}"#.to_vec(),
                    Operation::PlaybackProgressUpdate => br#"{"data":[{"pid":"show-a","eid":"ep-a","progress":12,"playedAt":"2026-01-01T10:30:00Z"}]}"#.to_vec(),
                    _ => unreachable!(),
                };
                let calls = Mutex::new(0);
                let writes = Mutex::new(Vec::new());
                let client = AccountClient::new(dir.path(), store, |op, _, headers: HeaderMap, body: Option<Vec<u8>>| {
                    *calls.lock().unwrap() += 1;
                    if !matches!(op, Operation::RefreshToken) {
                        writes.lock().unwrap().push((headers["x-jike-device-id"].to_str().unwrap().to_owned(), headers["x-jike-access-token"].to_str().unwrap().to_owned(), body));
                    }
                    let (status, body) = if matches!(op, Operation::RefreshToken) {
                        (200, json!({"x-jike-access-token":"synthetic-new-access","x-jike-refresh-token":"synthetic-new-refresh"}))
                    } else if headers["x-jike-access-token"] == "synthetic-old-access" {
                        (if service_code { 200 } else { 401 }, json!({"code":401}))
                    } else { (200, json!({"data":{"kind":"ACK"}})) };
                    Ok(ApiResponse { status, headers: HeaderMap::new(), body: serde_json::to_vec(&body).unwrap() })
                }).unwrap();
                assert_eq!(
                    client
                        .request(operation, None, Some(payload.clone()))
                        .unwrap()
                        .status,
                    200
                );
                assert_eq!(*calls.lock().unwrap(), 3);
                let writes = writes.lock().unwrap();
                assert_eq!(writes.len(), 2);
                assert_eq!(writes[0].0, "synthetic-device");
                assert_eq!(writes[1].0, "synthetic-device");
                assert_eq!(writes[0].1, "synthetic-old-access");
                assert_eq!(writes[1].1, "synthetic-new-access");
                assert_eq!(writes[0].2.as_deref(), Some(payload.as_slice()));
                assert_eq!(writes[0].2, writes[1].2);
            }
        }
    }

    #[test]
    fn write_retries_only_unambiguous_integral_401() {
        for (status, body, retry) in [
            (200, br#"{"code":401.0}"#.as_slice(), true),
            (200, br#"{"code":4.01e2}"#.as_slice(), true),
            (
                200,
                br#"{"code":401,"message":"session\u0020expired"}"#.as_slice(),
                true,
            ),
            (200, br#"{"code":401,"\u0063ode":0}"#.as_slice(), false),
            (200, br#"{"code":401,"success":"true"}"#.as_slice(), false),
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
            } else {
                assert!(
                    outcome.is_err(),
                    "ambiguous response must not succeed: {body:?}"
                );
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
    fn approved_empty_queue_conflicts_accept_json_null_but_not_damaged_json() {
        let dir = tempfile::tempdir().unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        }
        let session = json!({"accessToken":"synthetic-access","refreshToken":"synthetic-refresh","deviceId":"synthetic-device"});
        for (index, (body, expected)) in [
            (&b""[..], true),
            (&b" \nnull\t"[..], true),
            (&b"nul"[..], false),
        ]
        .into_iter()
        .enumerate()
        {
            let path = dir.path().join(index.to_string());
            std::fs::create_dir(&path).unwrap();
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o700)).unwrap();
            }
            let store = Store::default();
            coordination::commit(
                &path,
                &store,
                0,
                false,
                &serde_json::to_vec(&session).unwrap(),
            )
            .unwrap();
            let client = AccountClient::new(&path, store, move |_, _, _, _| {
                Ok(ApiResponse {
                    status: 409,
                    headers: HeaderMap::new(),
                    body: body.to_vec(),
                })
            })
            .unwrap();
            let response =
                client.request_write_path(Operation::PlaylistPatch, None, Some(b"{}".to_vec()));
            assert_eq!(response.is_ok(), expected, "body: {body:?}");
            if !expected {
                assert!(matches!(response, Err("MUTATION_UNCONFIRMED")));
            }
        }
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
            Ok(ApiResponse { status, headers: HeaderMap::new(), body: if calls == 1 { Vec::new() } else { serde_json::to_vec(&body).unwrap() } })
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
