use crate::{
    Format,
    network::Operation,
    write_cli,
    writes::{Response, Transport},
};
use serde_json::{Value, json};

struct Failure(&'static str);
impl Transport for Failure {
    fn request(
        &mut self,
        _: Operation,
        _: Option<&str>,
        _: Option<Value>,
    ) -> Result<Response, &'static str> {
        Err(self.0)
    }
}

#[test]
fn argument_validation_precedes_account_access() {
    for args in [
        vec!["queue", "add", "-bad"],
        vec!["progress", "set", "episode-1", "--seconds", "-1"],
        vec!["queue", "add", "episode-1", "extra"],
    ] {
        assert!(write_cli::parse(&args).is_err());
    }
    assert!(write_cli::parse(&["progress", "set", "--seconds", "0", "episode-1"]).is_ok());
}

#[test]
fn authentication_and_ambiguous_errors_are_structured_and_safe() {
    let command = write_cli::parse(&["queue", "add", "episode-1"]).unwrap();
    let (text, status) = write_cli::execute(
        command,
        &mut Failure("AUTH_EXPIRED"),
        Format::Json,
        "2026-12-10T02:30:00-08:00",
    );
    let result: Value = serde_json::from_str(&text).unwrap();
    assert_eq!(status, 1);
    assert_eq!(result["code"], "AUTH_EXPIRED");
    assert!(
        result["help"]
            .as_str()
            .unwrap()
            .contains("xyz-axi auth status")
    );
    assert!(result.get("status").is_none());
    let command = write_cli::parse(&["progress", "set", "episode-1", "--seconds", "1"]).unwrap();
    let (text, status) = write_cli::execute(
        command,
        &mut Failure("NETWORK_ERROR"),
        Format::Json,
        "2026-12-10T02:30:00-08:00",
    );
    let result: Value = serde_json::from_str(&text).unwrap();
    assert_eq!(status, 1);
    assert_eq!(result["code"], "NETWORK_ERROR");
    assert!(
        result["help"]
            .as_str()
            .unwrap()
            .contains("outcome may be unknown")
    );
    assert_ne!(result, json!({"status":"updated"}));
}
