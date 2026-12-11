use crate::network::{ApiResponse, Operation};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use serde_json::{Value, json};
use unicode_segmentation::UnicodeSegmentation;

type Error = (&'static str, String, u8);
fn bad(message: impl Into<String>) -> Error {
    ("VALIDATION_ERROR", message.into(), 2)
}
fn failure(code: &'static str, message: &str) -> Error {
    (code, message.into(), 1)
}
fn shape() -> Error {
    failure("INVALID_RESPONSE_SHAPE", "Unexpected episode response")
}

fn optional_string<'a>(object: &'a Value, key: &str) -> Result<Option<&'a str>, Error> {
    match object.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(s)) => Ok(Some(s)),
        _ => Err(shape()),
    }
}
fn plain(value: Option<&str>) -> Value {
    value
        .map(|s| Value::String(crate::sanitize::plain_text(s)))
        .unwrap_or(Value::Null)
}
fn clean_id(value: Option<&str>) -> Option<String> {
    value
        .map(crate::sanitize::plain_text)
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty())
}

pub fn media_id(record: &Value) -> Result<Option<String>, Error> {
    if let Some(id) = clean_id(optional_string(record, "transcriptMediaId")?) {
        return Ok(Some(id));
    }
    for (key, field) in [("transcript", "mediaId"), ("media", "id")] {
        match record.get(key) {
            None | Some(Value::Null) => {}
            Some(v) if v.is_object() => {
                if let Some(id) = clean_id(optional_string(v, field)?) {
                    if key != "media" || !id.contains("://") {
                        return Ok(Some(id));
                    }
                }
            }
            _ => return Err(shape()),
        }
    }
    Ok(None)
}

pub fn record<'a>(root: &'a Value, eid: &str) -> Result<&'a Value, Error> {
    let data = root
        .get("data")
        .filter(|v| v.is_object())
        .ok_or_else(shape)?;
    let id = optional_string(data, "eid")?
        .filter(|s| !s.trim().is_empty())
        .ok_or_else(shape)?
        .trim();
    if id != eid {
        return Err(failure("EPISODE_ID_MISMATCH", "Episode id did not match"));
    }
    Ok(data)
}

fn render_view(root: &Value, eid: &str, full: bool) -> Result<Value, Error> {
    let data = record(root, eid)?;
    let podcast = match data.get("podcast") {
        None | Some(Value::Null) => None,
        Some(v) if v.is_object() => Some(v),
        _ => return Err(shape()),
    };
    let title = plain(optional_string(data, "title")?);
    let direct_pid = clean_id(optional_string(data, "pid")?);
    let nested_pid = if let Some(v) = podcast {
        clean_id(optional_string(v, "pid")?)
    } else {
        None
    };
    let pid = direct_pid.or(nested_pid);
    let podcast_title = if let Some(v) = podcast {
        clean_id(optional_string(v, "title")?)
    } else {
        None
    };
    let pub_date = clean_id(optional_string(data, "pubDate")?);
    let duration = match data.get("duration") {
        None | Some(Value::Null) => Value::Null,
        Some(v) if v.as_u64().is_some() => v.clone(),
        _ => return Err(shape()),
    };
    let mut result = json!({"eid":eid,"title":title,"pid":pid,"podcast_title":podcast_title,"duration_seconds":duration,"pub_date":pub_date,"has_transcript_media_id":media_id(data)?.is_some()});
    let mut truncated = false;
    for field in ["description", "shownotes"] {
        let text = optional_string(data, field)?.map(crate::sanitize::html_text);
        let length = text.as_ref().map(|s| s.graphemes(true).count());
        let cut = !full && length.is_some_and(|n| n > 1000);
        let shown = text.map(|s| {
            if cut {
                s.graphemes(true).take(1000).collect::<String>()
            } else {
                s
            }
        });
        result[field] = json!(shown);
        result[format!("{field}_characters")] = json!(length);
        result[format!("{field}_truncated")] = json!(cut);
        truncated |= cut;
    }
    result["truncated"] = json!(truncated);
    if truncated {
        result["help"] = json!(format!("Run xyz-axi episode view {eid} --full"));
    }
    Ok(result)
}

struct Cursor {
    value: Value,
    seen: Vec<Value>,
}
fn valid_cursor(value: &Value) -> bool {
    matches!(value, Value::String(s) if !s.trim().is_empty())
        || matches!(value, Value::Object(m) if !m.is_empty())
}
fn cursor_value(raw: &str) -> Result<Cursor, Error> {
    if raw.len() > 4096 {
        return Err(bad("Invalid --cursor"));
    }
    let wrapped = raw.starts_with("c1.");
    let bytes = URL_SAFE_NO_PAD
        .decode(raw.strip_prefix("c1.").unwrap_or(raw))
        .map_err(|_| bad("Invalid --cursor"))?;
    let decoded: Value = serde_json::from_slice(&bytes).map_err(|_| bad("Invalid --cursor"))?;
    if wrapped {
        let value = decoded
            .get("cursor")
            .filter(|v| valid_cursor(v))
            .ok_or_else(|| bad("Invalid --cursor"))?
            .clone();
        let seen = decoded
            .get("seen")
            .and_then(Value::as_array)
            .filter(|v| v.len() <= 64 && v.iter().all(valid_cursor))
            .ok_or_else(|| bad("Invalid --cursor"))?
            .clone();
        if seen.contains(&value) {
            return Err(bad("Invalid --cursor"));
        }
        Ok(Cursor { value, seen })
    } else if valid_cursor(&decoded) {
        Ok(Cursor {
            value: decoded,
            seen: Vec::new(),
        })
    } else {
        Err(bad("Invalid --cursor"))
    }
}
fn cursor_token(value: Option<&Value>, input: Option<&Cursor>) -> Result<Option<String>, Error> {
    let Some(value) = value else {
        return Ok(None);
    };
    let normalized = match value {
        Value::Null => return Ok(None),
        Value::String(s) if s.is_empty() => return Ok(None),
        Value::String(s) if s.trim().is_empty() => {
            return Err(failure("CURSOR_ANOMALY", "Invalid pagination cursor"));
        }
        Value::String(s) => json!(s.trim()),
        Value::Object(m) if m.is_empty() => return Ok(None),
        Value::Object(_) => value.clone(),
        _ => return Err(failure("CURSOR_ANOMALY", "Invalid pagination cursor")),
    };
    let mut seen = input.map(|c| c.seen.clone()).unwrap_or_default();
    if let Some(input) = input {
        if input.value == normalized || seen.contains(&normalized) {
            return Err(failure("CURSOR_ANOMALY", "Pagination cursor repeated"));
        }
        seen.push(input.value.clone());
    }
    if seen.len() > 64 {
        return Err(failure("CURSOR_ANOMALY", "Pagination history too large"));
    }
    let bytes =
        serde_json::to_vec(&json!({"cursor":normalized,"seen":seen})).map_err(|_| shape())?;
    let token = format!("c1.{}", URL_SAFE_NO_PAD.encode(bytes));
    if token.len() > 4096 {
        return Err(failure("CURSOR_ANOMALY", "Pagination cursor too large"));
    }
    Ok(Some(token))
}

fn comment_row(value: &Value, fields: &[&str]) -> Result<Value, Error> {
    if !value.is_object() {
        return Err(shape());
    }
    let id = clean_id(optional_string(value, "id")?).ok_or_else(shape)?;
    let author = match value.get("author") {
        None | Some(Value::Null) => None,
        Some(v) if v.is_object() => clean_id(optional_string(v, "nickname")?),
        _ => return Err(shape()),
    };
    let text = plain(optional_string(value, "text")?);
    let created_at = clean_id(optional_string(value, "createdAt")?);
    let number = |name: &str| -> Result<Value, Error> {
        match value.get(name) {
            None | Some(Value::Null) => Ok(Value::Null),
            Some(v) if v.as_u64().is_some() => Ok(v.clone()),
            _ => Err(shape()),
        }
    };
    let pinned = match value.get("pinned") {
        None | Some(Value::Null) => Value::Null,
        Some(v) if v.is_boolean() => v.clone(),
        _ => return Err(shape()),
    };
    let all = json!({"id":id,"author_nickname":author,"text":text,"like_count":number("likeCount")?,"reply_count":number("threadReplyCount")?,"pinned":pinned,"created_at":created_at});
    let mut row = serde_json::Map::new();
    for field in fields {
        row.insert((*field).into(), all[*field].clone());
    }
    Ok(Value::Object(row))
}

pub fn response_json(response: ApiResponse) -> Result<Value, Error> {
    if let Some(code) = crate::network::blocked(&response) {
        return Err(failure(code, "The service rejected the request"));
    }
    if !(200..300).contains(&response.status) {
        return Err(failure("REQUEST_FAILED", "The service request failed"));
    }
    let value: Value = serde_json::from_slice(&response.body).map_err(|_| shape())?;
    if value.get("success").and_then(Value::as_bool) == Some(false)
        || value
            .get("code")
            .and_then(Value::as_i64)
            .is_some_and(|v| v != 0 && v != 200)
    {
        return Err(failure("REQUEST_FAILED", "The service request failed"));
    }
    Ok(value)
}

pub fn run<F>(args: &[&str], mut request: F) -> Result<Value, Error>
where
    F: FnMut(Operation, Option<&str>, Option<Vec<u8>>) -> Result<ApiResponse, &'static str>,
{
    if args == ["--help"] || args == ["-h"] {
        return Ok(
            json!({"usage":"xyz-axi episode <view|comments> <eid> [options]", "description":"Inspect an episode or its primary comments"}),
        );
    }
    let action = args
        .first()
        .copied()
        .ok_or_else(|| bad("Missing episode subcommand"))?;
    if !["view", "comments"].contains(&action) {
        return Err(bad(format!("Unknown episode subcommand: {action}")));
    }
    if args.len() == 2 && ["--help", "-h"].contains(&args[1]) {
        return Ok(if action == "view" {
            json!({"usage":"xyz-axi episode view <eid> [--full]", "description":"Read episode details with a 1,000-character preview"})
        } else {
            json!({"usage":"xyz-axi episode comments <eid> [--limit N] [--cursor token] [--order hot|time|timestamp] [--fields fields]", "description":"Read primary comments for an episode"})
        });
    }
    let mut eid = None;
    let mut full = false;
    let mut limit = 20usize;
    let mut cursor = None;
    let mut order = "hot";
    let mut fields = vec!["id", "author_nickname", "text", "like_count"];
    let mut seen = std::collections::HashSet::new();
    let mut i = 1;
    while i < args.len() {
        let arg = args[i];
        if arg == "--full" && action == "view" {
            if !seen.insert(arg) {
                return Err(bad("Repeated --full"));
            }
            full = true;
            i += 1;
            continue;
        }
        if arg.starts_with('-') {
            if action != "comments"
                || !["--limit", "--cursor", "--order", "--fields"].contains(&arg)
                || !seen.insert(arg)
            {
                return Err(bad(format!("Unknown or repeated option: {arg}")));
            }
            let value = *args
                .get(i + 1)
                .filter(|v| !v.is_empty() && !v.starts_with("--"))
                .ok_or_else(|| bad(format!("Missing value for {arg}")))?;
            match arg {
                "--limit" => {
                    limit = value
                        .parse()
                        .map_err(|_| bad("--limit requires 1 to 100"))?;
                    if !(1..=100).contains(&limit) {
                        return Err(bad("--limit requires 1 to 100"));
                    }
                }
                "--cursor" => cursor = Some(cursor_value(value)?),
                "--order" => {
                    if !["hot", "time", "timestamp"].contains(&value) {
                        return Err(bad("--order requires hot, time, or timestamp"));
                    }
                    order = value;
                }
                "--fields" => {
                    fields = value.split(',').collect();
                    let allowed = [
                        "id",
                        "author_nickname",
                        "text",
                        "like_count",
                        "reply_count",
                        "pinned",
                        "created_at",
                    ];
                    let unique: std::collections::HashSet<_> = fields.iter().collect();
                    if unique.len() != fields.len() || fields.iter().any(|f| !allowed.contains(f)) {
                        return Err(bad("Invalid --fields"));
                    }
                }
                _ => unreachable!(),
            }
            i += 2;
        } else {
            if eid.replace(arg).is_some() {
                return Err(bad("Unexpected extra argument"));
            }
            i += 1;
        }
    }
    let eid = eid.ok_or_else(|| bad("A valid episode id is required"))?;
    Operation::EpisodeGet
        .url(Some(eid))
        .map_err(|_| bad("A valid episode id is required"))?;
    if action == "view" {
        let response = request(Operation::EpisodeGet, Some(eid), None)
            .map_err(|code| failure(code, "Unable to fetch episode"))?;
        return render_view(&response_json(response)?, eid, full);
    }
    let mut body = json!({"owner":{"id":eid,"type":"EPISODE"},"order":order.to_ascii_uppercase(),"limit":limit});
    if let Some(cursor) = &cursor {
        body["loadMoreKey"] = cursor.value.clone();
    }
    let response = request(
        Operation::CommentPrimaryList,
        None,
        Some(serde_json::to_vec(&body).unwrap()),
    )
    .map_err(|code| failure(code, "Unable to fetch comments"))?;
    let root = response_json(response)?;
    let outer = root.get("data").ok_or_else(shape)?;
    let (entries, raw_cursor) = if let Some(entries) = outer.as_array() {
        (entries, root.get("loadMoreKey"))
    } else if root.get("loadMoreKey").is_none() {
        (
            outer
                .get("data")
                .and_then(Value::as_array)
                .ok_or_else(shape)?,
            outer.get("loadMoreKey"),
        )
    } else {
        return Err(shape());
    };
    let next = cursor_token(raw_cursor, cursor.as_ref())?;
    let mut comments = Vec::new();
    for item in entries.iter().take(limit) {
        comments.push(comment_row(item, &fields)?);
    }
    let total = root.get("totalCount").or_else(|| outer.get("totalCount"));
    if total.is_some_and(|n| !n.is_null() && n.as_u64().is_none()) {
        return Err(shape());
    }
    let mut value = json!({"eid":eid,"order":order,"returned":comments.len(),"total_count":total,"truncated":entries.len()>limit,"has_more":next.is_some(),"next_cursor":next,"comments":comments});
    if comments.is_empty() {
        value["message"] = json!(if cursor.is_some() || next.is_some() {
            "No comments on this page"
        } else {
            "No comments found for this episode"
        });
    }
    if next.is_some() {
        value["help"] = json!(format!(
            "Run xyz-axi episode comments {eid} --order {order} --cursor <next_cursor>"
        ));
    }
    Ok(value)
}

#[cfg(test)]
mod tests {
    use super::*;
    fn response(body: Value) -> ApiResponse {
        ApiResponse {
            status: 200,
            headers: Default::default(),
            body: serde_json::to_vec(&body).unwrap(),
        }
    }
    #[test]
    fn approved_view_cleans_and_truncates_only_when_needed() {
        let notes = format!("<p>{}</p><script>ignore</script>", "文".repeat(1050));
        let body = json!({"data":{"eid":"ep-100","title":"\u{1b}[31m测试单集\u{1b}[0m","description":"简短描述","shownotes":notes,"duration":1820,"podcast":{"pid":"pod-100","title":"测试播客"}}});
        let preview = run(&["view", "ep-100"], |_, _, _| Ok(response(body.clone()))).unwrap();
        assert_eq!(preview["title"], "测试单集");
        assert_eq!(preview["shownotes_characters"], 1050);
        assert_eq!(preview["shownotes"].as_str().unwrap().chars().count(), 1000);
        assert_eq!(preview["truncated"], true);
        assert!(preview.get("help").is_some());
        let full = run(&["view", "ep-100", "--full"], |_, _, _| {
            Ok(response(body.clone()))
        })
        .unwrap();
        assert_eq!(full["shownotes"].as_str().unwrap().chars().count(), 1050);
        assert_eq!(full["truncated"], false);
        assert!(full.get("help").is_none());
        let linked = json!({"data":{"eid":"ep-100","description":"<p>Read <a href=\"https://example.org/notes\">notes</a> &amp; listen</p><style>hidden</style>"}});
        let result = run(&["view", "ep-100"], |_, _, _| Ok(response(linked.clone()))).unwrap();
        assert_eq!(
            result["description"],
            "Read notes (https://example.org/notes) & listen"
        );
        let family = "👨‍👩‍👧‍👦";
        let emoji = json!({"data":{"eid":"ep-100","description":family.repeat(1001)}});
        let result = run(&["view", "ep-100"], |_, _, _| Ok(response(emoji.clone()))).unwrap();
        assert_eq!(result["description_characters"], 1001);
        assert_eq!(result["description"], family.repeat(1000));
    }
    #[test]
    fn approved_comments_default_fields_empty_and_cursor_loop() {
        let data = json!({"data":{"data":[{"id":"c-1","text":"\u{1b}[32m第一条主评论\u{1b}[0m","likeCount":0,"threadReplyCount":2,"pinned":true,"author":{"nickname":"听友A"}}],"loadMoreKey":{"id":"c-1","direction":"NEXT"},"totalCount":1}});
        let first = run(&["comments", "ep-comments-1"], |_, _, _| {
            Ok(response(data.clone()))
        })
        .unwrap();
        assert_eq!(first["comments"][0].as_object().unwrap().len(), 4);
        assert_eq!(first["comments"][0]["text"], "第一条主评论");
        let selected = run(
            &[
                "comments",
                "ep-comments-1",
                "--fields",
                "id,reply_count,pinned",
            ],
            |_, _, _| Ok(response(data.clone())),
        )
        .unwrap();
        assert_eq!(
            selected["comments"][0],
            json!({"id":"c-1", "reply_count":2, "pinned":true})
        );
        let cursor = first["next_cursor"].as_str().unwrap();
        let repeated = run(
            &["comments", "ep-comments-1", "--cursor", cursor],
            |_, _, _| Ok(response(data.clone())),
        )
        .unwrap_err();
        assert_eq!(repeated.0, "CURSOR_ANOMALY");
        let next_page = json!({"data":{"data":[],"loadMoreKey":{"id":"c-2","direction":"NEXT"}}});
        let second = run(
            &["comments", "ep-comments-1", "--cursor", cursor],
            |_, _, _| Ok(response(next_page.clone())),
        )
        .unwrap();
        assert_eq!(second["message"], "No comments on this page");
        let second_cursor = second["next_cursor"].as_str().unwrap();
        let looped = run(
            &["comments", "ep-comments-1", "--cursor", second_cursor],
            |_, _, _| Ok(response(data.clone())),
        )
        .unwrap_err();
        assert_eq!(looped.0, "CURSOR_ANOMALY");
        let empty = run(&["comments", "ep-comments-1"], |_, _, _| {
            Ok(response(json!({"data":[]})))
        })
        .unwrap();
        assert_eq!(empty["returned"], 0);
        assert_eq!(empty["message"], "No comments found for this episode");
    }
}
