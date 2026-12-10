use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use serde_json::Value;

pub fn encode(cursor: &Value) -> Result<String, &'static str> {
    if cursor.is_null() || cursor.as_str().is_some_and(|s| s.trim().is_empty()) {
        return Err("INVALID_CURSOR");
    }
    let bytes = serde_json::to_vec(cursor).map_err(|_| "INVALID_CURSOR")?;
    let encoded = URL_SAFE_NO_PAD.encode(bytes);
    if encoded.len() > 8192 {
        return Err("INVALID_CURSOR");
    }
    Ok(format!("cur1:{encoded}"))
}

pub fn decode(token: &str) -> Result<Value, &'static str> {
    let encoded = token
        .strip_prefix("cur1:")
        .filter(|s| !s.is_empty())
        .ok_or("INVALID_CURSOR")?;
    if encoded.len() > 8192 {
        return Err("INVALID_CURSOR");
    }
    let bytes = URL_SAFE_NO_PAD
        .decode(encoded)
        .map_err(|_| "INVALID_CURSOR")?;
    let value: Value = serde_json::from_slice(&bytes).map_err(|_| "INVALID_CURSOR")?;
    if value.is_null() || value.as_str().is_some_and(|s| s.trim().is_empty()) {
        return Err("INVALID_CURSOR");
    }
    Ok(value)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn approved_cursor_round_trips_opaque_json() {
        let cursor = json!({"skip":20});
        assert_eq!(encode(&cursor).unwrap(), "cur1:eyJza2lwIjoyMH0");
        assert_eq!(decode("cur1:eyJza2lwIjoyMH0").unwrap(), cursor);
        assert!(decode("cur1:").is_err());
    }
}
