use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr, ToSocketAddrs};
use std::time::Duration;
use url::Url;

const LIMIT: usize = 10 * 1024 * 1024;

pub(crate) fn valid_episode_id(value: &str) -> bool {
    value
        .as_bytes()
        .first()
        .is_some_and(u8::is_ascii_alphanumeric)
        && value.len() <= 128
        && value
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || c == b'-' || c == b'_')
}

#[derive(Clone, Copy, Debug)]
pub enum Operation {
    QrCreate,
    QrPoll,
    WebGetMe,
    RefreshToken,
    ProfileGet,
    HistoryList,
    PlaybackProgressList,
    UserStatsGet,
    PlaylistPull,
    PlaylistPatch,
    EpisodeGet,
    PlaybackProgressUpdate,
    InboxList,
    TopListGet,
    EditorPickList,
    DiscoveryFeedList,
    CommentPrimaryList,
    EpisodeTranscriptGet,
}

impl Operation {
    pub fn endpoint(
        self,
    ) -> (
        &'static str,
        &'static str,
        &'static str,
        Option<&'static str>,
    ) {
        match self {
            Self::QrCreate => (
                "POST",
                "web-api.xiaoyuzhoufm.com",
                "/v1/auth/qrcode/create",
                None,
            ),
            Self::QrPoll => (
                "POST",
                "web-api.xiaoyuzhoufm.com",
                "/v1/auth/qrcode/login",
                None,
            ),
            Self::WebGetMe => ("GET", "web-api.xiaoyuzhoufm.com", "/web/user/get-me", None),
            Self::RefreshToken => (
                "POST",
                "api.xiaoyuzhoufm.com",
                "/app_auth_tokens.refresh",
                None,
            ),
            Self::ProfileGet => ("GET", "api.xiaoyuzhoufm.com", "/v1/profile/get", None),
            Self::HistoryList => (
                "POST",
                "api.xiaoyuzhoufm.com",
                "/v1/episode-played/list-history",
                None,
            ),
            Self::PlaybackProgressList => (
                "POST",
                "api.xiaoyuzhoufm.com",
                "/v1/playback-progress/list",
                None,
            ),
            Self::UserStatsGet => (
                "GET",
                "api.xiaoyuzhoufm.com",
                "/v1/user-stats/get",
                Some("uid"),
            ),
            Self::PlaylistPull => ("POST", "api.xiaoyuzhoufm.com", "/v1/playlist/pull", None),
            Self::PlaylistPatch => ("POST", "api.xiaoyuzhoufm.com", "/v1/playlist/patch", None),
            Self::EpisodeGet => (
                "GET",
                "api.xiaoyuzhoufm.com",
                "/v1/episode/get",
                Some("eid"),
            ),
            Self::PlaybackProgressUpdate => (
                "POST",
                "api.xiaoyuzhoufm.com",
                "/v1/playback-progress/update",
                None,
            ),
            Self::InboxList => ("POST", "api.xiaoyuzhoufm.com", "/v2/inbox/list", None),
            Self::TopListGet => (
                "GET",
                "api.xiaoyuzhoufm.com",
                "/v1/top-list/get",
                Some("category"),
            ),
            Self::EditorPickList => (
                "POST",
                "api.xiaoyuzhoufm.com",
                "/v1/editor-pick/list-history",
                None,
            ),
            Self::DiscoveryFeedList => (
                "POST",
                "api.xiaoyuzhoufm.com",
                "/v1/discovery-feed/list",
                None,
            ),
            Self::CommentPrimaryList => (
                "POST",
                "api.xiaoyuzhoufm.com",
                "/v1/comment/list-primary",
                None,
            ),
            Self::EpisodeTranscriptGet => (
                "POST",
                "api.xiaoyuzhoufm.com",
                "/v1/episode-transcript/get",
                None,
            ),
        }
    }

    pub fn url(self, query: Option<&str>) -> Result<Url, &'static str> {
        let (_, host, path, allowed) = self.endpoint();
        if allowed.is_some() != query.is_some() {
            return Err("invalid query");
        }
        if let Some(value) = query {
            if value.is_empty() || value.trim() != value {
                return Err("invalid query");
            }
            if allowed == Some("eid") && !valid_episode_id(value) {
                return Err("invalid episode id");
            }
            if allowed == Some("category")
                && ![
                    "HOT_EPISODES_IN_24_HOURS",
                    "SKYROCKET_EPISODES",
                    "NEW_STAR_EPISODES",
                ]
                .contains(&value)
            {
                return Err("invalid category");
            }
        }
        let mut url =
            Url::parse(&format!("https://{host}{path}")).map_err(|_| "invalid endpoint")?;
        if let (Some(name), Some(value)) = (allowed, query) {
            url.query_pairs_mut().append_pair(name, value);
        }
        Ok(url)
    }
}

fn public_v4(ip: Ipv4Addr) -> bool {
    let [a, b, c, _] = ip.octets();
    !(a == 0
        || a == 10
        || a == 127
        || a >= 224
        || (a == 100 && (64..=127).contains(&b))
        || (a == 169 && b == 254)
        || (a == 172 && (16..=31).contains(&b))
        || (a == 192 && (b == 168 || (b == 0 && (c == 0 || c == 2)) || (b == 88 && c == 99)))
        || (a == 198 && (b == 18 || b == 19 || (b == 51 && c == 100)))
        || (a == 203 && b == 0 && c == 113))
}

fn public_v6(ip: Ipv6Addr) -> bool {
    let s = ip.segments();
    (s[0] & 0xe000) == 0x2000
        && s[0] != 0x2002
        && !(s[0] == 0x2001 && (s[1] <= 0x01ff || s[1] == 0x0db8))
        && !(s[0] == 0x3fff && (s[1] & 0xf000) == 0)
}

pub fn public_address(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v) => public_v4(v),
        IpAddr::V6(v) => public_v6(v),
    }
}

pub(crate) fn cdn_url(raw: &str) -> Result<Url, &'static str> {
    let authority = raw
        .split_once("://")
        .ok_or("invalid URL")?
        .1
        .split(['/', '?', '#'])
        .next()
        .ok_or("invalid URL")?;
    let explicit_port = if authority.starts_with('[') {
        authority
            .find(']')
            .is_none_or(|end| end + 1 != authority.len())
    } else {
        authority.contains(':')
    };
    if authority.contains('@') || authority.contains('\\') || explicit_port {
        return Err("invalid CDN URL");
    }
    let url = Url::parse(raw).map_err(|_| "invalid URL")?;
    if url.scheme() != "https"
        || url.host_str().is_none()
        || !url.username().is_empty()
        || url.password().is_some()
        || url.port().is_some()
        || url.fragment().is_some()
    {
        return Err("invalid CDN URL");
    }
    match url.host() {
        Some(url::Host::Ipv4(ip)) if !public_address(ip.into()) => {
            return Err("non-public address");
        }
        Some(url::Host::Ipv6(ip)) if !public_address(ip.into()) => {
            return Err("non-public address");
        }
        Some(url::Host::Domain(host)) => {
            let host = host.trim_end_matches('.').to_ascii_lowercase();
            if ["localhost", "local", "internal", "localhost.localdomain"]
                .iter()
                .any(|suffix| host == *suffix || host.ends_with(&format!(".{suffix}")))
            {
                return Err("non-public address");
            }
        }
        _ => {}
    }
    Ok(url)
}

fn read_limited(reader: &mut impl std::io::Read) -> Result<Vec<u8>, &'static str> {
    use std::io::Read;
    let mut bytes = Vec::new();
    reader
        .take((LIMIT + 1) as u64)
        .read_to_end(&mut bytes)
        .map_err(|_| "response failed")?;
    if bytes.len() > LIMIT {
        return Err("payload too large");
    }
    Ok(bytes)
}

fn validate_addresses(addresses: &[SocketAddr]) -> Result<(), &'static str> {
    if addresses.is_empty() || addresses.iter().any(|a| !public_address(a.ip())) {
        return Err("non-public address");
    }
    Ok(())
}

fn hardened_builder(timeout: Duration) -> reqwest::blocking::ClientBuilder {
    reqwest::blocking::Client::builder()
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .timeout(timeout)
}

fn cdn_builder() -> reqwest::blocking::ClientBuilder {
    hardened_builder(Duration::from_secs(30))
}

fn download_transcript(
    client: &reqwest::blocking::Client,
    url: Url,
) -> Result<Vec<u8>, &'static str> {
    let mut response = client
        .get(url)
        .header(reqwest::header::ACCEPT, "application/json")
        .header(reqwest::header::USER_AGENT, "Xiaoyuzhou/2.99.1(android 28)")
        .send()
        .map_err(|error| {
            if error.is_timeout() {
                "download timed out"
            } else {
                "download connection failed"
            }
        })?;
    if !response.status().is_success() {
        return Err("download HTTP error");
    }
    if response.content_length().is_some_and(|n| n > LIMIT as u64) {
        return Err("payload too large");
    }
    read_limited(&mut response)
}

pub fn fetch_transcript(raw: &str) -> Result<Vec<u8>, &'static str> {
    let url = cdn_url(raw)?;
    let host = url.host_str().ok_or("missing host")?;
    let addresses: Vec<SocketAddr> = (host, 443)
        .to_socket_addrs()
        .map_err(|_| "DNS lookup failed")?
        .collect();
    validate_addresses(&addresses)?;
    let client = cdn_builder()
        .resolve_to_addrs(host, &addresses)
        .build()
        .map_err(|_| "client setup failed")?;
    download_transcript(&client, url)
}

pub struct ApiResponse {
    pub status: u16,
    pub headers: reqwest::header::HeaderMap,
    pub body: Vec<u8>,
}

pub struct ApiClient(reqwest::blocking::Client);
impl ApiClient {
    pub fn new() -> Result<Self, &'static str> {
        let client = hardened_builder(Duration::from_secs(20))
            .build()
            .map_err(|_| "client setup failed")?;
        Ok(Self(client))
    }

    pub fn send(
        &self,
        operation: Operation,
        query: Option<&str>,
        headers: reqwest::header::HeaderMap,
        body: Option<Vec<u8>>,
    ) -> Result<ApiResponse, &'static str> {
        for name in headers.keys() {
            if matches!(
                name.as_str(),
                "cookie" | "host" | "proxy-authorization" | "authorization"
            ) {
                return Err("forbidden header");
            }
        }
        let url = operation.url(query)?;
        let method = reqwest::Method::from_bytes(operation.endpoint().0.as_bytes())
            .map_err(|_| "invalid method")?;
        let mut request = self.0.request(method, url).headers(headers);
        if let Some(bytes) = body {
            request = request.body(bytes);
        }
        let mut response = request.send().map_err(|_| "request failed")?;
        if response.status().is_redirection() {
            return Err("redirect rejected");
        }
        let status = response.status().as_u16();
        let headers = response.headers().clone();
        let bytes = read_limited(&mut response)?;
        Ok(ApiResponse {
            status,
            headers,
            body: bytes,
        })
    }
}

pub fn blocked(response: &ApiResponse) -> Option<&'static str> {
    let body: serde_json::Value =
        serde_json::from_slice(&response.body).unwrap_or(serde_json::Value::Null);
    let code = body.get("code").and_then(serde_json::Value::as_i64);
    blocked_with_codes(
        response.status,
        &body,
        code == Some(1003),
        code == Some(403),
    )
}

pub fn blocked_with_body(status: u16, body: &serde_json::Value) -> Option<&'static str> {
    let code = body.get("code").and_then(serde_json::Value::as_f64);
    blocked_with_codes(status, body, code == Some(1003.0), code == Some(403.0))
}

fn blocked_with_codes(
    status: u16,
    body: &serde_json::Value,
    challenge: bool,
    forbidden: bool,
) -> Option<&'static str> {
    if challenge {
        return Some("CHALLENGE_REQUIRED");
    }
    let tag = ["error", "type", "reason"]
        .iter()
        .find_map(|key| body.get(key).and_then(serde_json::Value::as_str))
        .unwrap_or("");
    let message = ["message", "msg", "toast"]
        .iter()
        .find_map(|key| body.get(key).and_then(serde_json::Value::as_str))
        .unwrap_or("");
    let combined = format!("{} {}", tag.to_lowercase(), message.to_lowercase());
    if ["captcha", "challenge", "geetest", "slider", "滑动", "人机"]
        .iter()
        .any(|marker| combined.contains(marker))
    {
        return Some("CHALLENGE_REQUIRED");
    }
    if status == 403 || forbidden {
        return Some("FORBIDDEN");
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn cdn_does_not_send_credentials_or_follow_redirect() {
        use rustls::pki_types::{PrivateKeyDer, PrivatePkcs8KeyDer};
        use std::io::{Read, Write};
        use std::net::TcpListener;
        use std::sync::Arc;
        let rcgen::CertifiedKey { cert, signing_key } =
            rcgen::generate_simple_self_signed(vec!["cdn.test".into()]).unwrap();
        let certificate = cert.der().clone();
        let key = PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(signing_key.serialize_der()));
        let server_config = rustls::ServerConfig::builder()
            .with_no_client_auth()
            .with_single_cert(vec![certificate.clone()], key)
            .unwrap();
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        let target = TcpListener::bind("127.0.0.1:0").unwrap();
        target.set_nonblocking(true).unwrap();
        let redirect = format!("https://{}/redirected", target.local_addr().unwrap());
        let server = std::thread::spawn(move || {
            let (socket, _) = listener.accept().unwrap();
            socket
                .set_read_timeout(Some(Duration::from_secs(5)))
                .unwrap();
            let connection = rustls::ServerConnection::new(Arc::new(server_config)).unwrap();
            let mut stream = rustls::StreamOwned::new(connection, socket);
            let mut request = Vec::new();
            let mut chunk = [0u8; 1024];
            while !request.windows(4).any(|window| window == b"\r\n\r\n") {
                let n = stream.read(&mut chunk).unwrap();
                assert!(n > 0);
                request.extend_from_slice(&chunk[..n]);
                assert!(request.len() < 16384);
            }
            write!(stream, "HTTP/1.1 302 Found\r\nLocation: {redirect}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").unwrap();
            stream.flush().unwrap();
            String::from_utf8(request).unwrap()
        });
        let trusted = reqwest::Certificate::from_der(certificate.as_ref()).unwrap();
        let client = cdn_builder()
            .add_root_certificate(trusted)
            .resolve_to_addrs("cdn.test", &[address])
            .build()
            .unwrap();
        assert!(
            download_transcript(
                &client,
                Url::parse("https://cdn.test/transcript.json").unwrap()
            )
            .is_err()
        );
        let request = server.join().unwrap().to_ascii_lowercase();
        assert!(request.contains("accept: application/json\r\n"));
        assert!(request.contains("user-agent: xiaoyuzhou/2.99.1(android 28)\r\n"));
        assert!(!request.contains("cookie:"));
        assert!(!request.contains("authorization:"));
        assert!(!request.contains("x-jike-"));
        assert_eq!(
            target.accept().unwrap_err().kind(),
            std::io::ErrorKind::WouldBlock
        );
    }

    #[test]
    fn mixed_dns_answers_are_rejected() {
        let public = "1.1.1.1:443".parse().unwrap();
        let private = "127.0.0.1:443".parse().unwrap();
        assert!(validate_addresses(&[public]).is_ok());
        assert!(validate_addresses(&[public, private]).is_err());
        assert!(validate_addresses(&[]).is_err());
    }

    #[test]
    fn streamed_transcript_limit_is_enforced() {
        let mut bytes = b"[]".to_vec();
        bytes.resize(LIMIT, b' ');
        assert_eq!(
            read_limited(&mut bytes.as_slice()).unwrap().len(),
            10 * 1024 * 1024
        );
        bytes.push(b' ');
        assert_eq!(
            read_limited(&mut bytes.as_slice()).unwrap_err(),
            "payload too large"
        );
    }
}
