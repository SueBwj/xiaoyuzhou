use serde_json::{Value, json};

pub(crate) fn non_negative_integer(value: &Value) -> Option<i64> {
    if let Some(integer) = value.as_i64() {
        return (integer >= 0).then_some(integer);
    }
    let number = value.as_f64()?;
    if number.is_finite()
        && number >= 0.0
        && number.fract() == 0.0
        && number < 9_223_372_036_854_775_808.0
    {
        Some(number as i64)
    } else {
        None
    }
}

pub fn snapshot(root: &Value) -> Result<(Value, u8), &'static str> {
    let data = root
        .get("data")
        .and_then(Value::as_object)
        .ok_or("INVALID_RESPONSE")?;
    let (seconds, status) = match data.get("totalPlayedSeconds") {
        None => (None, "missing"),
        Some(Value::Null) => (None, "explicit_null"),
        Some(value) => match non_negative_integer(value) {
            Some(value) => (Some(value), "present"),
            None => (None, "invalid_value"),
        },
    };
    let count = |field: &str| data.get(field).and_then(non_negative_integer);
    Ok((
        json!({
            "source": "account",
            "total_played_seconds": seconds,
            "total_played_formatted": seconds.map(|n| format!("{}h {}m", n / 3600, (n % 3600) / 60)),
            "total_played_status": status,
            "subscription_count": count("subscriptionCount"),
            "following_count": count("followingCount"),
            "follower_count": count("followerCount"),
            "uid_present": true,
        }),
        u8::from(status == "invalid_value"),
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn approved_stats_distinguish_zero_missing_null_and_invalid() {
        let (zero, code) = snapshot(&json!({"data":{"totalPlayedSeconds":0}})).unwrap();
        assert_eq!(code, 0);
        assert_eq!(zero["total_played_seconds"], 0);
        assert_eq!(zero["total_played_formatted"], "0h 0m");
        assert_eq!(zero["total_played_status"], "present");
        let (missing, code) = snapshot(&json!({"data":{}})).unwrap();
        assert_eq!(code, 0);
        assert_eq!(missing["total_played_status"], "missing");
        let (null, code) = snapshot(&json!({"data":{"totalPlayedSeconds":null}})).unwrap();
        assert_eq!(code, 0);
        assert_eq!(null["total_played_status"], "explicit_null");
        let (invalid, code) = snapshot(&json!({"data":{"totalPlayedSeconds":-1}})).unwrap();
        assert_eq!(code, 1);
        assert_eq!(invalid["total_played_status"], "invalid_value");
        assert_eq!(invalid["total_played_seconds"], Value::Null);
        let (integral, code) =
            snapshot(&json!({"data":{"totalPlayedSeconds":12.0,"subscriptionCount":0.0}})).unwrap();
        assert_eq!(code, 0);
        assert_eq!(integral["total_played_seconds"], 12);
        assert_eq!(integral["subscription_count"], 0);
        let (fraction, code) = snapshot(&json!({"data":{"totalPlayedSeconds":12.5}})).unwrap();
        assert_eq!(code, 1);
        assert_eq!(fraction["total_played_status"], "invalid_value");
    }
}
