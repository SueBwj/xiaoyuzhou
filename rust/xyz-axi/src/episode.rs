use crate::network::Operation;
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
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

fn media_id(record: &Value) -> Result<Option<String>, Error> {
    if let Some(id) = clean_id(optional_string(record, "transcriptMediaId")?) {
        return Ok(Some(id));
    }
    for (key, field) in [("transcript", "mediaId"), ("media", "id")] {
        match record.get(key) {
            None | Some(Value::Null) => {}
            Some(v) if v.is_object() => {
                if let Some(id) = clean_id(optional_string(v, field)?)
                    && (key != "media" || !id.contains("://"))
                {
                    return Ok(Some(id));
                }
            }
            _ => return Err(shape()),
        }
    }
    Ok(None)
}

fn record<'a>(root: &'a Value, eid: &str) -> Result<&'a Value, Error> {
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

pub struct Episode<'a> {
    title: Option<&'a str>,
    pid: Option<&'a str>,
    podcast_title: Option<&'a str>,
    duration_seconds: Option<i64>,
    pub_date: Option<&'a str>,
    description: Option<&'a str>,
    shownotes: Option<&'a str>,
    pub transcript_media_id: Option<String>,
}

fn optional_nonnegative(value: &Value, key: &str) -> Result<Option<i64>, Error> {
    match value.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(value) => crate::stats::non_negative_integer(value)
            .map(Some)
            .ok_or_else(shape),
    }
}

pub fn parse<'a>(root: &'a Value, eid: &str) -> Result<Episode<'a>, Error> {
    let data = record(root, eid)?;
    let podcast = match data.get("podcast") {
        None | Some(Value::Null) => &Value::Null,
        Some(value) if value.is_object() => value,
        _ => return Err(shape()),
    };
    let pid = match optional_string(data, "pid")? {
        Some(pid) => Some(pid),
        None => optional_string(podcast, "pid")?,
    };
    Ok(Episode {
        title: optional_string(data, "title")?,
        pid,
        podcast_title: optional_string(podcast, "title")?,
        duration_seconds: optional_nonnegative(data, "duration")?,
        pub_date: optional_string(data, "pubDate")?,
        description: optional_string(data, "description")?,
        shownotes: optional_string(data, "shownotes")?,
        transcript_media_id: media_id(data)?,
    })
}

fn render_view(root: &Value, eid: &str, full: bool) -> Result<Value, Error> {
    let episode = parse(root, eid)?;
    let mut result = json!({
        "eid": eid,
        "title": plain(episode.title),
        "pid": clean_id(episode.pid),
        "podcast_title": clean_id(episode.podcast_title),
        "duration_seconds": episode.duration_seconds,
        "pub_date": clean_id(episode.pub_date),
        "has_transcript_media_id": episode.transcript_media_id.is_some(),
    });
    let mut truncated = false;
    for (field, raw) in [
        ("description", episode.description),
        ("shownotes", episode.shownotes),
    ] {
        let text = raw.map(crate::sanitize::html_text);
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
        result["help"] = json!([format!("Run `xyz-axi episode view {eid} --full`")]);
    }
    Ok(result)
}

const CURSOR_HISTORY_LIMIT: usize = 64;
const CURSOR_TOKEN_LIMIT: usize = 8192;

struct Cursor {
    value: Value,
    seen: Vec<String>,
}
fn valid_cursor(value: &Value) -> bool {
    matches!(value, Value::String(s) if !s.trim().is_empty())
        || matches!(value, Value::Object(m) if !m.is_empty())
}
fn cursor_digest(value: &Value) -> Result<String, Error> {
    let bytes = serde_json::to_vec(value).map_err(|_| shape())?;
    Ok(URL_SAFE_NO_PAD.encode(Sha256::digest(bytes)))
}
fn cursor_value(raw: &str) -> Result<Cursor, Error> {
    if raw.len() > CURSOR_TOKEN_LIMIT {
        return Err(bad("Invalid --cursor"));
    }
    let wrapped = raw.starts_with("c1.") || raw.starts_with("c2.");
    let old = raw.starts_with("c1.");
    let encoded = raw
        .strip_prefix("c1.")
        .or_else(|| raw.strip_prefix("c2."))
        .unwrap_or(raw);
    let bytes = URL_SAFE_NO_PAD
        .decode(encoded)
        .map_err(|_| bad("Invalid --cursor"))?;
    let decoded: Value = serde_json::from_slice(&bytes).map_err(|_| bad("Invalid --cursor"))?;
    if wrapped {
        let value = decoded
            .get("cursor")
            .filter(|v| valid_cursor(v))
            .ok_or_else(|| bad("Invalid --cursor"))?
            .clone();
        let history = decoded
            .get("seen")
            .and_then(Value::as_array)
            .filter(|v| v.len() <= CURSOR_HISTORY_LIMIT)
            .ok_or_else(|| bad("Invalid --cursor"))?;
        let seen: Vec<String> = history
            .iter()
            .map(|v| {
                if old && valid_cursor(v) {
                    cursor_digest(v)
                } else {
                    v.as_str()
                        .filter(|s| {
                            s.len() == 43 && URL_SAFE_NO_PAD.decode(s).is_ok_and(|b| b.len() == 32)
                        })
                        .map(str::to_owned)
                        .ok_or_else(|| bad("Invalid --cursor"))
                }
            })
            .collect::<Result<_, _>>()?;
        if seen.contains(&cursor_digest(&value)?) {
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
        let current = cursor_digest(&input.value)?;
        let upcoming = cursor_digest(&normalized)?;
        if current == upcoming || seen.contains(&upcoming) {
            return Err(failure("CURSOR_ANOMALY", "Pagination cursor repeated"));
        }
        if seen.len() == CURSOR_HISTORY_LIMIT {
            seen.remove(0);
        }
        seen.push(current);
    }
    if serde_json::to_vec(&normalized).map_err(|_| shape())?.len() > 3000 {
        return Err(failure("CURSOR_ANOMALY", "Pagination cursor too large"));
    }
    let bytes =
        serde_json::to_vec(&json!({"cursor":normalized,"seen":seen})).map_err(|_| shape())?;
    let token = format!("c2.{}", URL_SAFE_NO_PAD.encode(bytes));
    if token.len() > CURSOR_TOKEN_LIMIT {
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
    let pinned = match value.get("pinned") {
        None | Some(Value::Null) => Value::Null,
        Some(v) if v.is_boolean() => v.clone(),
        _ => return Err(shape()),
    };
    let all = json!({"id":id,"author_nickname":author,"text":text,"like_count":optional_nonnegative(value, "likeCount")?,"reply_count":optional_nonnegative(value, "threadReplyCount")?,"pinned":pinned,"created_at":created_at});
    let mut row = serde_json::Map::new();
    for field in fields {
        row.insert((*field).into(), all[*field].clone());
    }
    Ok(Value::Object(row))
}

pub fn run<F>(args: &[&str], mut request: F) -> Result<Value, Error>
where
    F: FnMut(Operation, Option<&str>, Option<Vec<u8>>) -> Result<Value, &'static str>,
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
    let mut fields = vec!["id", "author_nickname", "text", "like_count", "created_at"];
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
                    order = match value.to_ascii_lowercase().as_str() {
                        "hot" => "hot",
                        "time" => "time",
                        "timestamp" => "timestamp",
                        _ => return Err(bad("--order requires hot, time, or timestamp")),
                    };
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
        return render_view(&response, eid, full);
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
    let root = response;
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
    let totals = if root.get("totalCount").is_some() {
        &root
    } else {
        outer
    };
    let total = optional_nonnegative(totals, "totalCount")?;
    let mut value = json!({"eid":eid,"order":order,"returned":comments.len(),"total_count":total,"truncated":entries.len()>limit,"has_more":next.is_some(),"next_cursor":next,"comments":comments});
    if comments.is_empty() {
        value["message"] = json!(if cursor.is_some()
            || next.is_some()
            || total.is_some_and(|n| n > 0)
        {
            "No comments on this page"
        } else {
            "No comments found for this episode"
        });
    }
    if let Some(next) = &next {
        value["help"] = json!([format!(
            "Run xyz-axi episode comments {eid} --order {order} --limit {limit} --fields {} --cursor {next}",
            fields.join(",")
        )]);
    }
    Ok(value)
}

#[cfg(test)]
mod tests {
    use super::*;
    fn response(body: Value) -> Value {
        body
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
        let markup = json!({"data":{"eid":"ep-100","description":"<script>if (a < b) { run(); }</script><!-- editor's note --><p title=\"a > b\">Visible notes</p>","duration":12.0}});
        let result = run(&["view", "ep-100"], |_, _, _| Ok(response(markup.clone()))).unwrap();
        assert_eq!(result["description"], "Visible notes");
        assert_eq!(result["description_characters"], 13);
        assert_eq!(result["duration_seconds"], 12);
    }
    #[test]
    fn approved_empty_first_comment_page_with_next_is_not_zero_total() {
        let value = run(&["comments", "ep-comments-1"], |_, _, _| {
            Ok(response(
                json!({"data":{"data":[],"loadMoreKey":{"id":"c-2"}}}),
            ))
        })
        .unwrap();
        assert_eq!(value["message"], "No comments on this page");
    }
    #[test]
    fn approved_empty_later_last_comment_page_is_not_zero_total() {
        let cursor = cursor_token(Some(&json!({"id":"c-1"})), None)
            .unwrap()
            .unwrap();
        let value = run(
            &["comments", "ep-comments-1", "--cursor", &cursor],
            |_, _, _| Ok(response(json!({"data":[]}))),
        )
        .unwrap();
        assert_eq!(value["message"], "No comments on this page");
    }
    #[test]
    fn approved_comments_default_fields_empty_and_cursor_loop() {
        let data = json!({"data":{"data":[{"id":"c-1","text":"\u{1b}[32m第一条主评论\u{1b}[0m","likeCount":0,"threadReplyCount":2,"pinned":true,"author":{"nickname":"听友A"}}],"loadMoreKey":{"id":"c-1","direction":"NEXT"},"totalCount":1}});
        let first = run(
            &["comments", "ep-comments-1", "--order", "Time"],
            |op, query, body| {
                assert!(matches!(op, Operation::CommentPrimaryList));
                assert!(query.is_none());
                assert_eq!(
                    serde_json::from_slice::<Value>(&body.unwrap()).unwrap(),
                    json!({
                        "owner":{"id":"ep-comments-1","type":"EPISODE"}, "order":"TIME", "limit":20
                    })
                );
                Ok(response(data.clone()))
            },
        )
        .unwrap();
        assert_eq!(first["order"], "time");
        assert_eq!(first["comments"][0].as_object().unwrap().len(), 5);
        assert_eq!(first["comments"][0]["created_at"], Value::Null);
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
        let positive = run(&["comments", "ep-comments-1"], |_, _, _| {
            Ok(response(json!({"data":{"data":[],"totalCount":12.0}})))
        })
        .unwrap();
        assert_eq!(positive["total_count"], 12);
        assert_eq!(positive["message"], "No comments on this page");
        let first_empty = run(
            &[
                "comments",
                "ep-comments-1",
                "--limit",
                "7",
                "--fields",
                "id,pinned",
            ],
            |_, _, _| {
                Ok(response(
                    json!({"data":{"data":[],"loadMoreKey":{"id":"c-2"}}}),
                ))
            },
        )
        .unwrap();
        assert_eq!(first_empty["message"], "No comments on this page");
        let next_command = first_empty["help"][0].as_str().unwrap();
        assert!(next_command.contains("--limit 7 --fields id,pinned --cursor c2."));
        let last_empty = run(
            &[
                "comments",
                "ep-comments-1",
                "--cursor",
                first_empty["next_cursor"].as_str().unwrap(),
            ],
            |_, _, _| Ok(response(json!({"data":[]}))),
        )
        .unwrap();
        assert_eq!(last_empty["message"], "No comments on this page");
        let decimal = run(
            &[
                "comments",
                "ep-comments-1",
                "--fields",
                "id,like_count,reply_count",
            ],
            |_, _, _| {
                Ok(response(
                    json!({"data":[{"id":"c-1","likeCount":12.0,"threadReplyCount":2.0}]}),
                ))
            },
        )
        .unwrap();
        assert_eq!(
            decimal["comments"][0],
            json!({"id":"c-1","like_count":12,"reply_count":2})
        );
        let mut token = None;
        for n in 0..80 {
            let next = json!({"id":format!("c-{n}"),"sortKey":"x".repeat(500)});
            token = cursor_token(
                Some(&next),
                token
                    .as_deref()
                    .map(cursor_value)
                    .transpose()
                    .unwrap()
                    .as_ref(),
            )
            .unwrap();
        }
        let token = token.unwrap();
        assert!(token.len() <= CURSOR_TOKEN_LIMIT);
        assert_eq!(
            cursor_value(&token).unwrap().seen.len(),
            CURSOR_HISTORY_LIMIT
        );
    }
}
