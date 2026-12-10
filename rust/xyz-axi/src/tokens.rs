use reqwest::header::HeaderMap;
use serde_json::Value;

fn token(headers: &HeaderMap, body: &Value, name: &str) -> Result<String, ()> {
    let mut candidate: Option<String> = None;
    let headers = headers.get_all(name);
    let header_values = headers.iter().map(|value| value.to_str().map_err(|_| ()));
    let body_values = [
        body.get(name),
        body.get("data").and_then(|data| data.get(name)),
    ]
    .into_iter()
    .flatten()
    .filter(|value| !value.is_null())
    .map(|value| value.as_str().ok_or(()));
    for value in header_values.chain(body_values) {
        let value = value?.trim();
        if value.is_empty() {
            continue;
        }
        if value.contains(',') || value.chars().any(char::is_control) {
            return Err(());
        }
        if candidate.as_ref().is_some_and(|prior| prior != value) {
            return Err(());
        }
        candidate = Some(value.to_owned());
    }
    candidate.ok_or(())
}

pub fn has_candidates(headers: &HeaderMap, body: &Value) -> bool {
    ["x-jike-access-token", "x-jike-refresh-token"]
        .iter()
        .any(|name| {
            headers.contains_key(*name)
                || [
                    body.get(*name),
                    body.get("data").and_then(|data| data.get(*name)),
                ]
                .into_iter()
                .flatten()
                .any(|value| !value.is_null())
        })
}

pub fn pair(headers: &HeaderMap, body: &Value) -> Result<(String, String), ()> {
    Ok((
        token(headers, body, "x-jike-access-token")?,
        token(headers, body, "x-jike-refresh-token")?,
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn conflicting_response_tokens_are_rejected() {
        let mut headers = HeaderMap::new();
        headers.insert("x-jike-access-token", "synthetic-access".parse().unwrap());
        headers.insert("x-jike-refresh-token", "synthetic-refresh".parse().unwrap());
        let body = json!({"data": {"x-jike-access-token": "different-token"}});
        assert!(pair(&headers, &body).is_err());
        let consistent = json!({"data": {"x-jike-access-token": "synthetic-access"}});
        assert_eq!(
            pair(&headers, &consistent).unwrap(),
            ("synthetic-access".into(), "synthetic-refresh".into())
        );
    }
}
