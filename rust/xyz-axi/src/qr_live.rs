use crate::network::{ApiClient, Operation};
use crate::qr_protocol::{self, Poll, Ticket};
use reqwest::header::{HeaderMap, HeaderValue};
use serde_json::{Value, json};

pub struct LiveQR {
    client: ApiClient,
    device_id: String,
}

fn header(headers: &mut HeaderMap, name: &'static str, value: &str) -> Result<(), &'static str> {
    headers.insert(
        name,
        HeaderValue::from_str(value).map_err(|_| "INVALID_HEADER")?,
    );
    Ok(())
}

fn web_headers() -> Result<HeaderMap, &'static str> {
    let mut headers = HeaderMap::new();
    header(
        &mut headers,
        "content-type",
        "application/json;charset=UTF-8",
    )?;
    header(&mut headers, "accept", "application/json, text/plain, */*")?;
    header(
        &mut headers,
        "user-agent",
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1",
    )?;
    header(&mut headers, "origin", "https://accounts.xiaoyuzhoufm.com")?;
    header(
        &mut headers,
        "referer",
        "https://accounts.xiaoyuzhoufm.com/",
    )?;
    header(&mut headers, "x-midway-app-id", "v6worU4NnWyL")?;
    Ok(headers)
}

fn body(value: Value) -> Result<Vec<u8>, &'static str> {
    serde_json::to_vec(&value).map_err(|_| "INVALID_REQUEST")
}

impl LiveQR {
    pub fn new() -> Result<Self, &'static str> {
        Ok(Self {
            client: ApiClient::new()?,
            device_id: uuid::Uuid::new_v4().to_string(),
        })
    }
    pub fn device_id(&self) -> &str {
        &self.device_id
    }
    pub fn create(&self) -> Result<Ticket, &'static str> {
        let response = self
            .client
            .send(
                Operation::QrCreate,
                None,
                web_headers()?,
                Some(body(json!({"clientId":"xyz-web"}))?),
            )
            .map_err(|_| "NETWORK_ERROR")?;
        qr_protocol::ticket(&response)
    }
    pub fn poll(&self, id: &str) -> Result<Poll, &'static str> {
        let response = self
            .client
            .send(
                Operation::QrPoll,
                None,
                web_headers()?,
                Some(body(json!({"id":id}))?),
            )
            .map_err(|_| "NETWORK_ERROR")?;
        qr_protocol::poll(&response, id)
    }
    pub fn web_identity(&self, access: &str) -> Result<String, &'static str> {
        let mut headers = web_headers()?;
        header(&mut headers, "origin", "https://www.xiaoyuzhoufm.com")?;
        header(&mut headers, "referer", "https://www.xiaoyuzhoufm.com/")?;
        header(&mut headers, "x-jike-access-token", access)?;
        let response = self
            .client
            .send(Operation::WebGetMe, None, headers, None)
            .map_err(|_| "NETWORK_ERROR")?;
        identity(response)
    }
    pub fn listener_identity(&self, access: &str) -> Result<String, &'static str> {
        let headers = app_headers(&self.device_id, access)?;
        let response = self
            .client
            .send(Operation::ProfileGet, None, headers, None)
            .map_err(|_| "NETWORK_ERROR")?;
        identity(response)
    }
}

pub fn app_headers(device: &str, access: &str) -> Result<HeaderMap, &'static str> {
    let mut headers = HeaderMap::new();
    for (name, value) in [
        ("user-agent", "Xiaoyuzhou/2.98.0 (build:2908; iOS 26.2.1)"),
        ("market", "AppStore"),
        ("app-buildno", "2908"),
        ("os", "ios"),
        ("manufacturer", "Apple"),
        ("bundleid", "app.podcast.cosmos"),
        ("abtest-info", "{\"old_user_discovery_feed\":\"enable\"}"),
        ("accept-language", "zh-Hans-CN;q=1.0, zh-Hant-HK;q=0.9"),
        ("model", "iPhone18,1"),
        ("app-permissions", "100000"),
        ("accept", "*/*"),
        ("content-type", "application/json"),
        ("app-version", "2.98.0"),
        ("wificonnected", "true"),
        ("os-version", "26.2.1"),
        ("timezone", "Asia/Shanghai"),
        ("x-jike-device-id", device),
        ("x-jike-access-token", access),
    ] {
        header(&mut headers, name, value)?;
    }
    header(
        &mut headers,
        "local-time",
        &chrono::Local::now().to_rfc3339(),
    )?;
    Ok(headers)
}

fn identity(response: crate::network::ApiResponse) -> Result<String, &'static str> {
    if response.status == 429 {
        return Err("RATE_LIMITED");
    }
    if let Some(reason) = crate::network::blocked(&response) {
        return Err(reason);
    }
    let root: Value = serde_json::from_slice(&response.body).map_err(|_| "INVALID_RESPONSE")?;
    if !(200..300).contains(&response.status) {
        return Err("AUTH_FAILED");
    }
    let uid = root
        .pointer("/data/uid")
        .or_else(|| root.pointer("/data/user/uid"))
        .or_else(|| root.get("uid"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or("IDENTITY_MISMATCH")?;
    Ok(uid.to_owned())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn approved_identity_service_codes_do_not_round_into_terminal_errors() {
        for code in ["403.00000000000000001", "1003.00000000000000001"] {
            let response = crate::network::ApiResponse {
                status: 200,
                headers: HeaderMap::new(),
                body: format!(r#"{{"code":{code},"data":{{"uid":"listener-1"}}}}"#).into_bytes(),
            };
            assert_eq!(identity(response), Ok("listener-1".to_owned()));
        }
        for (code, reason) in [(403, "FORBIDDEN"), (1003, "CHALLENGE_REQUIRED")] {
            let response = crate::network::ApiResponse {
                status: 200,
                headers: HeaderMap::new(),
                body: format!(r#"{{"code":{code},"data":{{"uid":"listener-1"}}}}"#).into_bytes(),
            };
            assert_eq!(identity(response), Err(reason));
        }
    }

    #[test]
    fn identity_parser_rejects_challenge() {
        let response = |status, data: Value| crate::network::ApiResponse {
            status,
            headers: HeaderMap::new(),
            body: serde_json::to_vec(&data).unwrap(),
        };
        assert_eq!(
            identity(response(200, json!({"data":{"uid":"listener-1"}}))).unwrap(),
            "listener-1"
        );
        assert_eq!(
            identity(response(403, json!({"code":1003}))).unwrap_err(),
            "CHALLENGE_REQUIRED"
        );
    }
}
