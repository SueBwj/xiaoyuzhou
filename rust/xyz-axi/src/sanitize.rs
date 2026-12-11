use unicode_general_category::{GeneralCategory, get_general_category};

pub fn plain_text(raw: &str) -> String {
    if raw.is_ascii()
        && !raw
            .bytes()
            .any(|b| (b < 32 && b != b'\n' && b != b'\t') || b == 0x7f)
    {
        return raw.to_owned();
    }
    let bytes = raw.as_bytes();
    let mut out = String::with_capacity(raw.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'\r' {
            out.push('\n');
            i += 1;
            if bytes.get(i) == Some(&b'\n') {
                i += 1;
            }
            continue;
        }
        if bytes[i] == 0x1b {
            if bytes.get(i + 1) == Some(&b']') {
                let mut j = i + 2;
                while j < bytes.len() && bytes[j] != 0x07 && bytes[j] != 0x1b {
                    j += 1;
                }
                if bytes.get(j) == Some(&0x07) {
                    i = j + 1;
                    continue;
                }
                if bytes.get(j..j + 2) == Some(b"\x1b\\") {
                    i = j + 2;
                    continue;
                }
            }
            if bytes.get(i + 1) == Some(&b'[') {
                let mut j = i + 2;
                while bytes
                    .get(j)
                    .is_some_and(|b| b.is_ascii_digit() || *b == b';' || *b == b'?')
                {
                    j += 1;
                }
                while bytes.get(j).is_some_and(|b| (0x20..=0x2f).contains(b)) {
                    j += 1;
                }
                if bytes.get(j).is_some_and(|b| (0x40..=0x7e).contains(b)) {
                    i = j + 1;
                    continue;
                }
            }
            if bytes
                .get(i + 1)
                .is_some_and(|b| (0x40..=0x5a).contains(b) || (0x5c..=0x5f).contains(b))
            {
                i += 2;
                continue;
            }
        }
        let c = raw[i..].chars().next().expect("valid UTF-8");
        // Joiners preserve graphemes in scripts such as Persian and in emoji.
        if matches!(c, '\n' | '\t' | '\u{200c}' | '\u{200d}')
            || (!c.is_control() && get_general_category(c) != GeneralCategory::Format)
        {
            out.push(c);
        }
        i += c.len_utf8();
    }
    out
}

pub fn html_text(raw: &str) -> String {
    let input = plain_text(raw);
    if !input.contains('<') && !input.contains('&') {
        return input;
    }
    let mut output = String::with_capacity(input.len());
    let lower_input = input.to_ascii_lowercase();
    let mut i = 0;
    let mut suppressed: Option<String> = None;
    let mut anchor: Option<(usize, String)> = None;
    while i < input.len() {
        if let Some(active) = &suppressed {
            let needle = format!("</{active}");
            let Some(offset) = lower_input[i..].find(&needle) else {
                break;
            };
            i += offset;
            let next = lower_input.as_bytes().get(i + needle.len());
            if !next.is_some_and(|b| b.is_ascii_whitespace() || *b == b'>') {
                i += needle.len();
                continue;
            }
        }
        if input[i..].starts_with("<!--") {
            if let Some(end) = input[i + 4..].find("-->") {
                i += 4 + end + 3;
                continue;
            }
            break;
        }
        if input.as_bytes()[i] == b'<' {
            let mut quote = None;
            let end = input.as_bytes()[i + 1..]
                .iter()
                .position(|&b| {
                    if let Some(q) = quote {
                        if b == q {
                            quote = None;
                        }
                        false
                    } else if b == b'\'' || b == b'"' {
                        quote = Some(b);
                        false
                    } else {
                        b == b'>'
                    }
                })
                .map(|n| n + 1);
            if let Some(end) = end {
                let tag = &input[i + 1..i + end];
                let trimmed = tag.trim();
                let closing = trimmed.starts_with('/');
                let name = trimmed
                    .trim_start_matches('/')
                    .split(|c: char| c.is_whitespace() || c == '/')
                    .next()
                    .unwrap_or("")
                    .to_ascii_lowercase();
                if name.chars().all(|c| c.is_ascii_alphanumeric()) && !name.is_empty() {
                    if let Some(active) = &suppressed {
                        if closing && *active == name {
                            suppressed = None;
                        }
                    } else if !closing && (name == "script" || name == "style") {
                        suppressed = Some(name);
                    } else if !closing && name == "a" {
                        let lower = trimmed.to_ascii_lowercase();
                        if let Some(pos) = lower.find("href") {
                            let rest = trimmed[pos + 4..].trim_start();
                            if let Some(rest) = rest.strip_prefix('=').map(str::trim_start)
                                && let Some(quote @ ('\'' | '"')) = rest.chars().next()
                                && let Some(end) = rest[1..].find(quote)
                            {
                                let href = rest[1..1 + end].trim();
                                let lower_href = href.to_ascii_lowercase();
                                if lower_href.starts_with("https://")
                                    || lower_href.starts_with("http://")
                                {
                                    anchor = Some((output.len(), href.to_owned()));
                                }
                            }
                        }
                    } else if closing && name == "a" {
                        if let Some((start, href)) = anchor.take() {
                            let body = output[start..].trim();
                            if body.is_empty() {
                                output.push_str(&href);
                            } else if !body.contains(&href) {
                                output.push_str(&format!(" ({href})"));
                            }
                        }
                    } else if !closing && name == "li" {
                        output.push_str("- ");
                    } else if name == "br"
                        || (closing
                            && matches!(
                                name.as_str(),
                                "p" | "div"
                                    | "h1"
                                    | "h2"
                                    | "h3"
                                    | "h4"
                                    | "h5"
                                    | "h6"
                                    | "li"
                                    | "tr"
                                    | "blockquote"
                            ))
                    {
                        output.push('\n');
                    }
                    i += end + 1;
                    continue;
                }
                if suppressed.is_none() {
                    output.push_str(&input[i..i + end + 1]);
                }
                i += end + 1;
                continue;
            }
            if suppressed.is_none() {
                output.push_str(&input[i..]);
            }
            break;
        }
        let ch = input[i..].chars().next().unwrap();
        if suppressed.is_none() {
            output.push(ch);
        }
        i += ch.len_utf8();
    }
    let mut decoded = String::with_capacity(output.len());
    let mut tail = output.as_str();
    while let Some(pos) = tail.find('&') {
        decoded.push_str(&tail[..pos]);
        tail = &tail[pos..];
        let found = tail.as_bytes().iter().take(13).position(|&b| b == b';');
        let Some(end) = found else {
            decoded.push('&');
            tail = &tail[1..];
            continue;
        };
        let entity = &tail[1..end];
        let value = match entity {
            "amp" => Some('&'),
            "lt" => Some('<'),
            "gt" => Some('>'),
            "quot" => Some('"'),
            "apos" => Some('\''),
            "nbsp" => Some(' '),
            _ if entity.starts_with("#x") || entity.starts_with("#X") => {
                u32::from_str_radix(&entity[2..], 16)
                    .ok()
                    .and_then(char::from_u32)
            }
            _ if entity.starts_with('#') => {
                entity[1..].parse::<u32>().ok().and_then(char::from_u32)
            }
            _ => None,
        };
        if let Some(ch) = value {
            decoded.push(ch);
            tail = &tail[end + 1..];
        } else {
            decoded.push('&');
            tail = &tail[1..];
        }
    }
    decoded.push_str(tail);
    let clean = plain_text(&decoded);
    let mut result = String::with_capacity(clean.len());
    let mut newlines = 0;
    for ch in clean.trim().chars() {
        if ch == '\n' {
            newlines += 1;
            if newlines > 2 {
                continue;
            }
        } else {
            newlines = 0;
        }
        result.push(ch);
    }
    result
}
