use crate::network::{Operation, cdn_url, public_address};
use std::net::IpAddr;

#[test]
fn approved_api_endpoints_are_closed() {
    let cases = [
        (
            Operation::QrCreate,
            "POST",
            "web-api.xiaoyuzhoufm.com",
            "/v1/auth/qrcode/create",
        ),
        (
            Operation::QrPoll,
            "POST",
            "web-api.xiaoyuzhoufm.com",
            "/v1/auth/qrcode/login",
        ),
        (
            Operation::WebGetMe,
            "GET",
            "web-api.xiaoyuzhoufm.com",
            "/web/user/get-me",
        ),
        (
            Operation::RefreshToken,
            "POST",
            "api.xiaoyuzhoufm.com",
            "/app_auth_tokens.refresh",
        ),
        (
            Operation::ProfileGet,
            "GET",
            "api.xiaoyuzhoufm.com",
            "/v1/profile/get",
        ),
        (
            Operation::HistoryList,
            "POST",
            "api.xiaoyuzhoufm.com",
            "/v1/episode-played/list-history",
        ),
        (
            Operation::PlaybackProgressList,
            "POST",
            "api.xiaoyuzhoufm.com",
            "/v1/playback-progress/list",
        ),
        (
            Operation::UserStatsGet,
            "GET",
            "api.xiaoyuzhoufm.com",
            "/v1/user-stats/get",
        ),
        (
            Operation::PlaylistPull,
            "POST",
            "api.xiaoyuzhoufm.com",
            "/v1/playlist/pull",
        ),
        (
            Operation::PlaylistPatch,
            "POST",
            "api.xiaoyuzhoufm.com",
            "/v1/playlist/patch",
        ),
        (
            Operation::EpisodeGet,
            "GET",
            "api.xiaoyuzhoufm.com",
            "/v1/episode/get",
        ),
        (
            Operation::PlaybackProgressUpdate,
            "POST",
            "api.xiaoyuzhoufm.com",
            "/v1/playback-progress/update",
        ),
        (
            Operation::InboxList,
            "POST",
            "api.xiaoyuzhoufm.com",
            "/v2/inbox/list",
        ),
        (
            Operation::TopListGet,
            "GET",
            "api.xiaoyuzhoufm.com",
            "/v1/top-list/get",
        ),
        (
            Operation::EditorPickList,
            "POST",
            "api.xiaoyuzhoufm.com",
            "/v1/editor-pick/list-history",
        ),
        (
            Operation::DiscoveryFeedList,
            "POST",
            "api.xiaoyuzhoufm.com",
            "/v1/discovery-feed/list",
        ),
        (
            Operation::CommentPrimaryList,
            "POST",
            "api.xiaoyuzhoufm.com",
            "/v1/comment/list-primary",
        ),
        (
            Operation::EpisodeTranscriptGet,
            "POST",
            "api.xiaoyuzhoufm.com",
            "/v1/episode-transcript/get",
        ),
    ];
    for (operation, method, host, path) in cases {
        let actual = operation.endpoint();
        assert_eq!((actual.0, actual.1, actual.2), (method, host, path));
    }
}

#[test]
fn episode_endpoint_rejects_query_injection() {
    let url = Operation::EpisodeGet.url(Some("ep-a_1")).unwrap();
    assert_eq!(
        url.as_str(),
        "https://api.xiaoyuzhoufm.com/v1/episode/get?eid=ep-a_1"
    );
    assert!(Operation::EpisodeGet.url(Some("ep-a&uid=other")).is_err());
    assert!(Operation::EpisodeGet.url(None).is_err());
    assert!(Operation::ProfileGet.url(Some("extra")).is_err());
}

#[test]
fn public_address_filter_blocks_private_ranges() {
    for ip in [
        "127.0.0.1",
        "10.1.2.3",
        "100.64.1.2",
        "169.254.169.254",
        "192.168.1.1",
        "192.0.2.1",
        "::1",
        "fc00::1",
        "fe80::1",
        "::ffff:127.0.0.1",
        "2001:db8::1",
    ] {
        assert!(!public_address(ip.parse::<IpAddr>().unwrap()), "{ip}");
    }
    for ip in ["1.1.1.1", "2606:4700:4700::1111"] {
        assert!(public_address(ip.parse::<IpAddr>().unwrap()), "{ip}");
    }
}

#[test]
fn cdn_url_rejects_userinfo_port_and_fragment() {
    assert!(cdn_url("https://cdn.example.org/transcript.json").is_ok());
    for url in [
        "http://cdn.example.org/a",
        "https://user:secret@cdn.example.org/a",
        "https://cdn.example.org:8443/a",
        "https://cdn.example.org:443/a",
        "https://@cdn.example.org/a",
        "https://cdn.example.org/a#fragment",
    ] {
        assert!(cdn_url(url).is_err(), "{url}");
    }
}

#[test]
fn cdn_rejects_local_hosts_before_resolution_and_allows_public_192_networks() {
    for url in [
        "https://127.0.0.1/a",
        "https://[::1]/a",
        "https://169.254.169.254/a",
        "https://localhost./a",
        "https://device.local/a",
        "https://service.internal/a",
    ] {
        assert!(crate::network::cdn_url(url).is_err(), "{url}");
    }
    assert!(crate::network::public_address("192.0.1.1".parse().unwrap()));
    assert!(!crate::network::public_address(
        "192.0.2.1".parse().unwrap()
    ));
}
