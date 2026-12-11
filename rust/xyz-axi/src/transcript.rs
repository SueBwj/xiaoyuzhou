use serde_json::Value;
use unicode_segmentation::UnicodeSegmentation;

#[derive(Debug, PartialEq, Eq)]
pub struct Segment {
    pub start_ms: u64,
    pub text: String,
}

pub fn parse_segments(data: &[u8]) -> Result<Vec<Segment>, &'static str> {
    let value: Value = serde_json::from_slice(data).map_err(|_| "Invalid transcript JSON")?;
    let items = value.as_array().ok_or("Invalid transcript JSON")?;
    let mut segments = Vec::with_capacity(items.len());
    for item in items {
        let start_ms = item
            .get("startMs")
            .and_then(crate::stats::non_negative_integer)
            .filter(|n| *n <= 9_007_199_254_740_991)
            .map(|n| n as u64)
            .ok_or("Invalid transcript timestamp")?;
        let raw = item
            .get("text")
            .and_then(Value::as_str)
            .ok_or("Invalid transcript JSON")?;
        let text = crate::sanitize::plain_text(raw).trim().to_owned();
        if !text.is_empty() {
            segments.push(Segment { start_ms, text });
        }
    }
    segments.sort_by_key(|segment| segment.start_ms);
    let mut merged: Vec<Segment> = Vec::with_capacity(segments.len());
    for segment in segments {
        if let Some(last) = merged
            .last_mut()
            .filter(|last| last.start_ms == segment.start_ms)
        {
            last.text.push(' ');
            last.text.push_str(&segment.text);
        } else {
            merged.push(segment);
        }
    }
    Ok(merged)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn approved_local_transcript_preserves_order_at_equal_timestamps() {
        let input = br#"[{"startMs":5200,"text":"ask what you can do for your country."},{"startMs":0,"text":"And so, my fellow Americans:"},{"startMs":5200,"text":"ask not what your country can do for you"}]"#;
        assert_eq!(parse_segments(input).unwrap(), vec![
            Segment { start_ms: 0, text: "And so, my fellow Americans:".into() },
            Segment { start_ms: 5200, text: "ask what you can do for your country. ask not what your country can do for you".into() },
        ]);
    }
}

#[derive(Default)]
struct Options {
    input: Option<String>,
    eid: Option<String>,
    output: Option<String>,
    file_format: Option<String>,
    keyword: Option<String>,
    from: Option<f64>,
    to: Option<f64>,
    context: usize,
    limit: Option<usize>,
    full: bool,
}

fn parse_options(action: &str, args: &[&str]) -> Result<Options, String> {
    let mut opts = Options::default();
    let mut seen = std::collections::HashSet::new();
    let mut i = 0;
    while i < args.len() {
        let arg = args[i];
        if arg == "--full" && action == "view" {
            if !seen.insert(arg) {
                return Err("Repeated --full".into());
            }
            opts.full = true;
            i += 1;
            continue;
        }
        if arg.starts_with("--") {
            let allowed = match action {
                "view" => &["--input", "--eid", "--from", "--to"][..],
                "search" => &["--input", "--eid", "--from", "--to", "--context", "--limit"][..],
                "export" => &[
                    "--input",
                    "--eid",
                    "--from",
                    "--to",
                    "--output",
                    "--file-format",
                ][..],
                _ => return Err("Unknown transcript subcommand".into()),
            };
            if !allowed.contains(&arg) || !seen.insert(arg) {
                return Err(format!("Unknown or repeated option: {arg}"));
            }
            let value = args
                .get(i + 1)
                .filter(|v| !v.is_empty() && !v.starts_with("--"))
                .ok_or_else(|| format!("Missing value for {arg}"))?;
            match arg {
                "--input" => opts.input = Some((*value).into()),
                "--eid" => opts.eid = Some((*value).into()),
                "--output" => opts.output = Some((*value).into()),
                "--file-format" => opts.file_format = Some((*value).into()),
                "--from" | "--to" => {
                    let seconds: f64 = value.parse().map_err(|_| format!("Invalid {arg}"))?;
                    if !seconds.is_finite()
                        || !(0.0..=(i64::MAX as f64 / 1000.0)).contains(&seconds)
                    {
                        return Err(format!("Invalid {arg}"));
                    }
                    if arg == "--from" {
                        opts.from = Some(seconds);
                    } else {
                        opts.to = Some(seconds);
                    }
                }
                "--context" | "--limit" => {
                    let number: usize = value.parse().map_err(|_| format!("Invalid {arg}"))?;
                    if (arg == "--context" && number > 100)
                        || (arg == "--limit" && !(1..=1000).contains(&number))
                    {
                        return Err(format!("Invalid {arg}"));
                    }
                    if arg == "--context" {
                        opts.context = number;
                    } else {
                        opts.limit = Some(number);
                    }
                }
                _ => unreachable!(),
            }
            i += 2;
        } else {
            if action != "search" || opts.keyword.is_some() || arg.is_empty() {
                return Err("Unexpected argument".into());
            }
            opts.keyword = Some(arg.into());
            i += 1;
        }
    }
    if opts.input.is_some() == opts.eid.is_some() {
        return Err("Specify exactly one of --input or --eid".into());
    }
    if let Some(eid) = &opts.eid {
        crate::network::Operation::EpisodeGet
            .url(Some(eid))
            .map_err(|_| "Invalid --eid")?;
    }
    if action == "search" && opts.keyword.is_none() {
        return Err("A search keyword is required".into());
    }
    if action == "export" && opts.output.is_none() {
        return Err("--output is required".into());
    }
    if opts
        .file_format
        .as_deref()
        .is_some_and(|v| v != "json" && v != "markdown")
    {
        return Err("--file-format requires markdown or json".into());
    }
    if opts.from.zip(opts.to).is_some_and(|(from, to)| from >= to) {
        return Err("--from must be less than --to".into());
    }
    Ok(opts)
}

#[cfg(windows)]
fn read_input(path: &str) -> Result<Vec<u8>, &'static str> {
    crate::snapshot_file::read(std::path::Path::new(path))
}

#[cfg(unix)]
fn read_input(path: &str) -> Result<Vec<u8>, &'static str> {
    use std::io::Read;
    let mut options = std::fs::OpenOptions::new();
    options.read(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK);
    }
    let file = options.open(path).map_err(|_| "Cannot open input file")?;
    let metadata = file.metadata().map_err(|_| "Cannot inspect input file")?;
    if metadata.file_type().is_symlink() || !metadata.is_file() || metadata.len() > 10 * 1024 * 1024
    {
        return Err("Input must be a regular file no larger than 10 MiB");
    }
    let mut data = Vec::new();
    file.take(10 * 1024 * 1024 + 1)
        .read_to_end(&mut data)
        .map_err(|_| "Cannot read input file")?;
    if data.len() > 10 * 1024 * 1024 {
        return Err("Input exceeds 10 MiB");
    }
    Ok(data)
}

#[cfg(windows)]
fn write_new(path: &str, data: &[u8]) -> Result<(), &'static str> {
    crate::private_export_windows::write_new(std::path::Path::new(path), data)
}

#[cfg(unix)]
fn write_new(path: &str, data: &[u8]) -> Result<(), &'static str> {
    use std::io::Write;
    let target = std::path::Path::new(path);
    let parent = target
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| std::path::Path::new("."));
    let temporary = parent.join(format!(".xyz-axi-{}", uuid::Uuid::new_v4()));
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    {
        let mut file = options
            .open(&temporary)
            .map_err(|_| "Cannot create export")?;
        let result = (|| {
            use std::os::unix::fs::PermissionsExt;
            file.write_all(data).map_err(|_| "Cannot write export")?;
            file.set_permissions(std::fs::Permissions::from_mode(0o600))
                .map_err(|_| "Cannot protect export")?;
            file.sync_all().map_err(|_| "Cannot sync export")?;
            std::fs::hard_link(&temporary, target)
                .map_err(|_| "Cannot commit export; destination may already exist")?;
            Ok(())
        })();
        drop(file);
        let _ = std::fs::remove_file(&temporary);
        result
    }
}

fn process(action: &str, all: &[Segment], opts: &Options) -> Result<Value, &'static str> {
    use serde_json::json;
    let scoped: Vec<&Segment> = all
        .iter()
        .filter(|s| {
            let seconds = s.start_ms as f64 / 1000.0;
            opts.from.is_none_or(|from| seconds >= from) && opts.to.is_none_or(|to| seconds < to)
        })
        .collect();
    let characters: usize = scoped.iter().map(|s| s.text.graphemes(true).count()).sum();
    let mut matches = 0;
    let mut truncated = false;
    let mut selected: Vec<(u64, String)> = Vec::new();
    if action == "search" {
        let hits: Vec<usize> = scoped
            .iter()
            .enumerate()
            .filter(|(_, s)| s.text.contains(opts.keyword.as_deref().unwrap_or("")))
            .map(|(i, _)| i)
            .collect();
        matches = hits.len();
        let limit = opts.limit.unwrap_or(20);
        truncated = matches > limit;
        let mut included = vec![false; scoped.len()];
        for &i in hits.iter().take(limit) {
            let lo = i.saturating_sub(opts.context);
            let hi = i.saturating_add(opts.context).min(scoped.len() - 1);
            included[lo..=hi].fill(true);
        }
        selected.extend(
            scoped
                .iter()
                .zip(included)
                .filter(|(_, keep)| *keep)
                .map(|(s, _)| (s.start_ms, s.text.clone())),
        );
    } else if action == "view" && !opts.full {
        let mut remaining = 1000;
        for segment in &scoped {
            if remaining == 0 {
                break;
            }
            let text: String = segment.text.graphemes(true).take(remaining).collect();
            remaining -= text.graphemes(true).count();
            selected.push((segment.start_ms, text));
        }
        truncated = characters > 1000;
    } else {
        selected.extend(scoped.iter().map(|s| (s.start_ms, s.text.clone())));
    }
    let mut result = json!({"source": if opts.input.is_some() {"local_file"} else {"remote_transcript"}, "segments_total": all.len(), "characters": characters, "from_seconds": opts.from, "to_seconds": opts.to, "returned": selected.len(), "truncated": truncated});
    if let Some(eid) = &opts.eid {
        result["eid"] = json!(eid);
    }
    if action == "search" {
        result["matches"] = json!(matches);
    }
    if action == "view" && truncated {
        let source = if opts.input.is_some() {
            "--input <file>".to_owned()
        } else {
            format!("--eid {}", opts.eid.as_deref().unwrap_or(""))
        };
        result["help"] = json!([format!("Run `xyz-axi transcript view {source} --full`")]);
    }
    if let Some(path) = &opts.output {
        let file_format = opts.file_format.as_deref().unwrap_or("markdown");
        let data = if file_format == "json" {
            serde_json::to_vec_pretty(
                &selected
                    .iter()
                    .map(|(start_ms, text)| json!({"startMs": start_ms, "text": text}))
                    .collect::<Vec<_>>(),
            )
            .map_err(|_| "Cannot encode export")?
        } else {
            let lines: Vec<String> = selected
                .iter()
                .map(|(start_ms, text)| format!("[{start_ms} ms] {text}"))
                .collect();
            let mut output = lines.join("\n\n");
            if !lines.is_empty() {
                output.push('\n');
            }
            output.into_bytes()
        };
        write_new(path, &data)?;
        result["output"] = json!(path);
        result["file_format"] = json!(file_format);
    } else {
        result["segments"] = json!(
            selected
                .iter()
                .map(|(start_ms, text)| json!({"start_ms": start_ms, "text": text}))
                .collect::<Vec<_>>()
        );
    }
    Ok(result)
}

pub fn run<F, D>(
    args: &[&str],
    mut request: F,
    mut download: D,
) -> Result<Value, (&'static str, String, u8)>
where
    F: FnMut(
        crate::network::Operation,
        Option<&str>,
        Option<Vec<u8>>,
    ) -> Result<Value, &'static str>,
    D: FnMut(&str) -> Result<Vec<u8>, &'static str>,
{
    use serde_json::json;
    let validation = |message: String| ("VALIDATION_ERROR", message, 2);
    let failure = |code, message: &str| (code, message.to_owned(), 1);
    if args == ["--help"] || args == ["-h"] {
        return Ok(
            json!({"usage":"xyz-axi transcript <view|search|export> [options]", "description":"Inspect, search, or export a transcript", "help":"Use xyz-axi transcript view --help, search --help, or export --help"}),
        );
    }
    let action = args
        .first()
        .copied()
        .ok_or_else(|| validation("Missing transcript subcommand".into()))?;
    if !["view", "search", "export"].contains(&action) {
        return Err(validation(format!(
            "Unknown transcript subcommand: {action}"
        )));
    }
    if args.len() == 2 && ["--help", "-h"].contains(&args[1]) {
        return Ok(match action {
            "view" => {
                json!({"usage":"xyz-axi transcript view (--input <file>|--eid <eid>) [--from seconds] [--to seconds] [--full]", "description":"Preview a transcript; --full disables the 1,000-character limit"})
            }
            "search" => {
                json!({"usage":"xyz-axi transcript search <keyword> (--input <file>|--eid <eid>) [--from seconds] [--to seconds] [--context N] [--limit N]", "description":"Search transcript text and include surrounding segments"})
            }
            _ => {
                json!({"usage":"xyz-axi transcript export (--input <file>|--eid <eid>) --output <file> [--file-format markdown|json] [--from seconds] [--to seconds]", "description":"Write a private new transcript file without overwriting"})
            }
        });
    }
    if args.iter().any(|arg| matches!(*arg, "-h" | "--help")) {
        return Err(validation("Invalid help arguments".into()));
    }
    let opts = parse_options(action, &args[1..]).map_err(validation)?;
    let mut media_id_result = None;
    let bytes = if let Some(path) = &opts.input {
        read_input(path).map_err(|m| failure("LOCAL_IO_ERROR", m))?
    } else {
        let eid = opts.eid.as_deref().unwrap();
        let response = request(crate::network::Operation::EpisodeGet, Some(eid), None)
            .map_err(|code| failure(code, "Unable to fetch episode metadata"))?;
        let episode = crate::episode::parse(&response, eid)?;
        let media_id = episode.transcript_media_id.ok_or_else(|| {
            failure(
                "TRANSCRIPT_MEDIA_ID_MISSING",
                "Episode has no transcript media id",
            )
        })?;
        let payload = serde_json::to_vec(&json!({"eid":eid,"mediaId":media_id})).unwrap();
        media_id_result = Some(media_id);
        let response = request(
            crate::network::Operation::EpisodeTranscriptGet,
            None,
            Some(payload),
        )
        .map_err(|code| failure(code, "Unable to resolve transcript"))?;
        let root = response;
        let outer = root
            .get("data")
            .ok_or_else(|| failure("INVALID_RESPONSE_SHAPE", "Invalid transcript response"))?;
        if outer.is_null() {
            return Err(failure(
                "TRANSCRIPT_NOT_AVAILABLE",
                "Episode has no transcript available",
            ));
        }
        let target = outer.get("data").filter(|v| !v.is_null()).unwrap_or(outer);
        if !target.is_object() {
            return Err(failure(
                "INVALID_RESPONSE_SHAPE",
                "Invalid transcript response",
            ));
        }
        let url = match target.get("transcriptUrl") {
            None | Some(Value::Null) => {
                return Err(failure(
                    "TRANSCRIPT_NOT_AVAILABLE",
                    "Episode has no transcript available",
                ));
            }
            Some(Value::String(s)) if s.trim().is_empty() => {
                return Err(failure(
                    "TRANSCRIPT_NOT_AVAILABLE",
                    "Episode has no transcript available",
                ));
            }
            Some(Value::String(s)) => s.trim(),
            _ => return Err(failure("INVALID_RESPONSE_SHAPE", "Invalid transcript URL")),
        };
        crate::network::cdn_url(url)
            .map_err(|_| failure("DISALLOWED_REQUEST", "Transcript URL is not allowed"))?;
        download(url).map_err(|error| {
            let message = match error {
                "payload too large" => {
                    return failure("TRANSCRIPT_TOO_LARGE", "Remote transcript exceeds 10 MiB");
                }
                "DNS lookup failed" => "Unable to resolve the transcript host",
                "non-public address" => "Transcript host resolved to a non-public address",
                "download timed out" => "Transcript download timed out",
                "download connection failed" => "Unable to connect to the transcript server",
                "download HTTP error" => "Transcript server returned an unsuccessful HTTP response",
                "response failed" => "Unable to read the transcript response",
                _ => "Unable to download transcript",
            };
            failure("TRANSPORT_FAILURE", message)
        })?
    };
    let segments = parse_segments(&bytes).map_err(|message| {
        failure(
            if opts.input.is_some() {
                "LOCAL_IO_ERROR"
            } else {
                "INVALID_RESPONSE_SHAPE"
            },
            message,
        )
    })?;
    let mut result =
        process(action, &segments, &opts).map_err(|message| failure("LOCAL_IO_ERROR", message))?;
    if let Some(media_id) = media_id_result {
        result["media_id"] = json!(media_id);
    }
    Ok(result)
}

#[cfg(test)]
mod command_tests {
    use super::*;
    use std::fs;

    fn fixture() -> tempfile::TempDir {
        let dir = tempfile::tempdir().unwrap();
        fs::write(dir.path().join("speech.json"), br#"[{"startMs":5200,"text":"ask what you can do for your country."},{"startMs":0,"text":"And so, my fellow Americans:"},{"startMs":5200,"text":"ask not what your country can do for you"}]"#).unwrap();
        dir
    }

    fn local(args: &[&str]) -> Result<Value, (&'static str, String, u8)> {
        run(
            args,
            |_, _, _| panic!("local input requested the network"),
            |_| panic!("local input requested the CDN"),
        )
    }

    #[test]
    fn approved_search_empty_and_private_no_overwrite_export() {
        let dir = fixture();
        let input = dir.path().join("speech.json");
        let output = dir.path().join("result.json");
        let input = input.to_str().unwrap();
        let output = output.to_str().unwrap();
        let result = local(&["search", "Americans", "--input", input, "--context", "1"]).unwrap();
        assert_eq!(result["matches"], 1);
        assert_eq!(result["returned"], 2);
        let empty = local(&["search", "not present", "--input", input]).unwrap();
        assert_eq!(empty["matches"], 0);
        assert_eq!(empty["segments"], serde_json::json!([]));
        let args = [
            "export",
            "--input",
            input,
            "--output",
            output,
            "--file-format",
            "json",
        ];
        local(&args).unwrap();
        let original = fs::read(output).unwrap();
        let exported: Value = serde_json::from_slice(&original).unwrap();
        assert_eq!(exported[0]["text"], "And so, my fellow Americans:");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(
                fs::metadata(output).unwrap().permissions().mode() & 0o777,
                0o600
            );
        }
        assert_eq!(local(&args).unwrap_err().0, "LOCAL_IO_ERROR");
        assert_eq!(fs::read(output).unwrap(), original);
    }

    #[test]
    fn approved_remote_download_is_separate_from_authenticated_requests() {
        use serde_json::json;
        let mut operations = Vec::new();
        let result = run(
            &["view", "--eid", "episode-123"],
            |operation, _, _| {
                operations.push(operation);
                match operation {
                    crate::network::Operation::EpisodeGet => Ok(response(
                        json!({"data":{"eid":"episode-123","transcriptMediaId":"media-123"}}),
                    )),
                    crate::network::Operation::EpisodeTranscriptGet => Ok(response(
                        json!({"data":{"transcriptUrl":"https://cdn.example.org/speech.json"}}),
                    )),
                    _ => panic!("unexpected operation"),
                }
            },
            |url| {
                assert_eq!(url, "https://cdn.example.org/speech.json");
                Ok(br#"[{"startMs":0,"text":"And so, my fellow Americans:"}]"#.to_vec())
            },
        )
        .unwrap();
        assert_eq!(operations.len(), 2);
        assert_eq!(result["source"], "remote_transcript");
        assert_eq!(result["media_id"], "media-123");
        assert!(result.get("transcriptUrl").is_none());
        assert_eq!(
            result["segments"][0]["text"],
            "And so, my fellow Americans:"
        );
    }

    #[test]
    fn approved_remote_search_and_export_retain_media_id() {
        use serde_json::json;
        let dir = tempfile::tempdir().unwrap();
        let output = dir.path().join("speech.md");
        for args in [
            vec!["search", "Americans", "--eid", "episode-123"],
            vec![
                "export",
                "--eid",
                "episode-123",
                "--output",
                output.to_str().unwrap(),
            ],
        ] {
            let value = run(&args, |op, _, _| match op {
                crate::network::Operation::EpisodeGet => Ok(json!({"data":{"eid":"episode-123","transcriptMediaId":"media-123"}})),
                crate::network::Operation::EpisodeTranscriptGet => Ok(json!({"data":{"transcriptUrl":"https://cdn.example.org/speech.json?signature=private"}})),
                _ => panic!("unexpected operation"),
            }, |_| Ok(br#"[{"startMs":0,"text":"And so, my fellow Americans:"}]"#.to_vec())).unwrap();
            assert_eq!(value["media_id"], "media-123");
            assert!(!value.to_string().contains("signature=private"));
        }
    }

    fn response(body: Value) -> Value {
        body
    }

    #[test]
    fn rejects_invalid_episode_metadata_or_cdn_url_before_download() {
        use crate::network::Operation;
        use serde_json::json;

        for (duration, code) in [
            (json!("invalid"), "INVALID_RESPONSE_SHAPE"),
            (json!(4), "DISALLOWED_REQUEST"),
        ] {
            let error = run(
                &["view", "--eid", "episode-123"],
                |operation, _, _| match operation {
                    Operation::EpisodeGet => Ok(json!({"data":{"eid":"episode-123","duration":duration,"transcriptMediaId":"media-123"}})),
                    Operation::EpisodeTranscriptGet => {
                        assert_eq!(duration, 4);
                        Ok(json!({"data":{"transcriptUrl":"https://localhost/private.json"}}))
                    }
                    _ => panic!("unexpected operation"),
                },
                |_| panic!("invalid metadata must not lead to a download"),
            ).unwrap_err();
            assert_eq!(error.0, code);
        }
    }

    #[test]
    fn approved_remote_distinguishes_missing_media_and_unavailable_transcript() {
        use serde_json::json;
        let args = ["view", "--eid", "episode-123"];
        let missing = run(
            &args,
            |_, _, _| Ok(response(json!({"data":{"eid":"episode-123"}}))),
            |_| panic!("no CDN URL"),
        );
        assert_eq!(missing.unwrap_err().0, "TRANSCRIPT_MEDIA_ID_MISSING");
        let mut calls = 0;
        let unavailable = run(
            &args,
            |operation, query, payload| {
                calls += 1;
                match operation {
                    crate::network::Operation::EpisodeGet => {
                        assert_eq!(query, Some("episode-123"));
                        Ok(response(
                            json!({"data":{"eid":"episode-123","transcriptMediaId":"media-123"}}),
                        ))
                    }
                    crate::network::Operation::EpisodeTranscriptGet => {
                        assert_eq!(
                            serde_json::from_slice::<Value>(&payload.unwrap()).unwrap()["mediaId"],
                            "media-123"
                        );
                        Ok(response(json!({"data":null})))
                    }
                    _ => panic!("unexpected operation"),
                }
            },
            |_| panic!("no CDN URL"),
        );
        assert_eq!(calls, 2);
        assert_eq!(unavailable.unwrap_err().0, "TRANSCRIPT_NOT_AVAILABLE");
    }
}
