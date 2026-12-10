use crate::{
    account::AccountClient,
    coordination::CredentialStore,
    network::{ApiResponse, Operation},
};
use reqwest::header::HeaderMap;
use serde_json::Value;

pub fn json_response(response: ApiResponse) -> Result<Value, &'static str> {
    if !(200..300).contains(&response.status) {
        return Err("REQUEST_FAILED");
    }
    let value: Value = serde_json::from_slice(&response.body).map_err(|_| "INVALID_RESPONSE")?;
    if value.get("success").and_then(Value::as_bool) == Some(false)
        || value
            .get("code")
            .and_then(Value::as_i64)
            .is_some_and(|code| code != 0 && code != 200)
    {
        return Err("REQUEST_FAILED");
    }
    Ok(value)
}

pub fn stats<S, T>(client: &AccountClient<S, T>) -> Result<(Value, u8), &'static str>
where
    S: CredentialStore,
    T: Fn(Operation, Option<&str>, HeaderMap, Option<Vec<u8>>) -> Result<ApiResponse, &'static str>
        + Send
        + Sync,
{
    let profile = json_response(client.request(Operation::ProfileGet, None, None)?)?;
    let uid = profile
        .pointer("/data/uid")
        .or_else(|| profile.pointer("/data/user/uid"))
        .or_else(|| profile.get("uid"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|uid| !uid.is_empty())
        .ok_or("INVALID_RESPONSE")?;
    let response = json_response(client.request(Operation::UserStatsGet, Some(uid), None)?)?;
    crate::stats::snapshot(&response)
}
