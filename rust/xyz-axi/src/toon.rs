use serde_json::{Map, Value};

fn text(value: &str) -> String {
    // Recognize numeric-looking strings while scanning for TOON delimiters.
    #[derive(Clone, Copy)]
    enum Number {
        Start,
        Sign,
        Integer,
        Dot,
        Fraction,
        Exponent,
        ExponentSign,
        ExponentDigits,
        Invalid,
    }
    use Number::*;
    let bytes = value.as_bytes();
    let mut number = Start;
    let mut quoted = value.is_empty()
        || matches!(bytes.first(), Some(b' ' | b'-' | b'#'))
        || bytes.last() == Some(&b' ')
        || matches!(value, "true" | "false" | "null");
    let mut escaped = Vec::with_capacity(bytes.len() + 2);
    escaped.push(b'"');
    for byte in bytes {
        quoted |= *byte < 32 || b":\"\\[]{},".contains(byte);
        match *byte {
            b'"' => escaped.extend_from_slice(b"\\\""),
            b'\\' => escaped.extend_from_slice(b"\\\\"),
            b'\n' => escaped.extend_from_slice(b"\\n"),
            b'\r' => escaped.extend_from_slice(b"\\r"),
            b'\t' => escaped.extend_from_slice(b"\\t"),
            0..=31 => {
                const HEX: &[u8; 16] = b"0123456789abcdef";
                escaped.extend_from_slice(b"\\u00");
                escaped.push(HEX[(byte >> 4) as usize]);
                escaped.push(HEX[(byte & 15) as usize]);
            }
            _ => escaped.push(*byte),
        }
        number = match (number, *byte) {
            (Start, b'+' | b'-') => Sign,
            (Start | Sign | Integer, b'0'..=b'9') => Integer,
            (Integer, b'.') => Dot,
            (Dot | Fraction, b'0'..=b'9') => Fraction,
            (Integer | Fraction, b'e' | b'E') => Exponent,
            (Exponent, b'+' | b'-') => ExponentSign,
            (Exponent | ExponentSign | ExponentDigits, b'0'..=b'9') => ExponentDigits,
            _ => Invalid,
        };
    }
    quoted |= matches!(number, Integer | Fraction | ExponentDigits);
    if quoted {
        escaped.push(b'"');
        String::from_utf8(escaped).expect("escaped UTF-8")
    } else {
        value.to_owned()
    }
}

fn quote(value: &str) -> String {
    use std::fmt::Write;
    let mut result = String::with_capacity(value.len() + 2);
    result.push('"');
    for ch in value.chars() {
        match ch {
            '"' => result.push_str("\\\""),
            '\\' => result.push_str("\\\\"),
            '\n' => result.push_str("\\n"),
            '\r' => result.push_str("\\r"),
            '\t' => result.push_str("\\t"),
            c if (c as u32) < 32 => write!(result, "\\u{:04x}", c as u32).unwrap(),
            c => result.push(c),
        }
    }
    result.push('"');
    result
}

fn key(value: &str) -> String {
    let mut bytes = value.bytes();
    if matches!(bytes.next(), Some(b'a'..=b'z' | b'A'..=b'Z' | b'_'))
        && bytes.all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'.')
    {
        value.to_owned()
    } else {
        quote(value)
    }
}

fn primitive(value: &Value) -> bool {
    !value.is_array() && !value.is_object()
}

fn scalar(value: &Value) -> String {
    match value {
        Value::String(s) => text(s),
        Value::Number(n) if n.is_f64() => format_number(n.as_f64().expect("finite JSON number")),
        _ => value.to_string(),
    }
}

fn format_number(value: f64) -> String {
    if value == 0.0 {
        return "0".to_owned();
    }
    let raw = value.to_string().to_lowercase();
    if !(1e-6..1e21).contains(&value.abs()) {
        let scientific = format!("{value:e}");
        let (mantissa, exponent) = scientific.split_once('e').expect("scientific notation");
        let exponent: i32 = exponent.parse().expect("number exponent");
        return format!("{mantissa}e{exponent:+}");
    }
    let Some((mantissa, exp)) = raw.split_once('e') else {
        return raw.strip_suffix(".0").unwrap_or(&raw).to_owned();
    };
    let exponent: i32 = exp.parse().expect("number exponent");
    let negative = mantissa.starts_with('-');
    let unsigned = mantissa.strip_prefix('-').unwrap_or(mantissa);
    let point = unsigned.find('.').unwrap_or(unsigned.len()) as i32 + exponent;
    let digits = unsigned.replace('.', "");
    let expanded = if point <= 0 {
        format!("0.{}{}", "0".repeat((-point) as usize), digits)
    } else if point as usize >= digits.len() {
        format!("{}{}", digits, "0".repeat(point as usize - digits.len()))
    } else {
        format!(
            "{}.{}",
            &digits[..point as usize],
            &digits[point as usize..]
        )
    };
    if negative {
        format!("-{expanded}")
    } else {
        expanded
    }
}

#[derive(Clone)]
enum Column {
    Leaf(String),
    Group(String, Vec<Column>),
}

impl Column {
    fn name(&self) -> &str {
        match self {
            Self::Leaf(n) | Self::Group(n, _) => n,
        }
    }
    fn header(&self) -> String {
        match self {
            Self::Leaf(n) => key(n),
            Self::Group(n, children) => format!("{}{{{}}}", key(n), headers(children)),
        }
    }
}

fn headers(columns: &[Column]) -> String {
    columns
        .iter()
        .map(Column::header)
        .collect::<Vec<_>>()
        .join(",")
}

fn columns(values: &[&Value]) -> Option<Vec<Column>> {
    let first = values.first()?.as_object()?;
    if first.is_empty() {
        return None;
    }
    let objects: Vec<&Map<String, Value>> = values
        .iter()
        .map(|v| v.as_object())
        .collect::<Option<_>>()?;
    if !objects
        .iter()
        .all(|o| o.len() == first.len() && first.keys().all(|k| o.contains_key(k)))
    {
        return None;
    }
    first
        .keys()
        .map(|name| {
            let children: Vec<&Value> = objects.iter().map(|object| &object[name]).collect();
            if children.iter().all(|v| primitive(v)) {
                Some(Column::Leaf(name.clone()))
            } else {
                columns(&children).map(|nested| Column::Group(name.clone(), nested))
            }
        })
        .collect()
}

fn cells(value: &Value, schema: &[Column]) -> Vec<String> {
    let object = value.as_object().expect("table row object");
    schema
        .iter()
        .flat_map(|column| match column {
            Column::Leaf(_) => vec![scalar(&object[column.name()])],
            Column::Group(_, nested) => cells(&object[column.name()], nested),
        })
        .collect()
}

fn keyed(object: &Map<String, Value>, prefix: &str, indent: usize) -> Option<Vec<String>> {
    if object.len() < 2 {
        return None;
    }
    let schema = columns(&object.values().collect::<Vec<_>>())?;
    let mut lines = vec![format!(
        "{prefix}[{}:]{{{}}}:",
        object.len(),
        headers(&schema)
    )];
    for (name, value) in object {
        lines.push(format!(
            "{}{}: {}",
            " ".repeat(indent + 2),
            key(name),
            cells(value, &schema).join(",")
        ));
    }
    Some(lines)
}

fn fields(object: &Map<String, Value>, indent: usize) -> Vec<String> {
    object
        .iter()
        .flat_map(|(name, value)| field(name, value, indent, false))
        .collect()
}

fn field(name: &str, value: &Value, indent: usize, in_list: bool) -> Vec<String> {
    let prefix = format!("{}{}", " ".repeat(indent), key(name));
    match value {
        Value::Object(object) => {
            if let Some(lines) = keyed(object, &prefix, indent) {
                return lines;
            }
            let mut lines = vec![format!("{prefix}:")];
            lines.extend(fields(object, indent + 2));
            lines
        }
        Value::Array(values) if values.is_empty() => vec![format!("{prefix}: []")],
        Value::Array(values) if values.iter().all(primitive) => vec![format!(
            "{prefix}[{}]: {}",
            values.len(),
            values.iter().map(scalar).collect::<Vec<_>>().join(",")
        )],
        Value::Array(values) => {
            if !in_list && let Some(schema) = columns(&values.iter().collect::<Vec<_>>()) {
                let mut lines = vec![format!(
                    "{prefix}[{}]{{{}}}:",
                    values.len(),
                    headers(&schema)
                )];
                lines.extend(values.iter().map(|value| {
                    format!(
                        "{}{}",
                        " ".repeat(indent + 2),
                        cells(value, &schema).join(",")
                    )
                }));
                return lines;
            }
            let mut lines = vec![format!("{prefix}[{}]:", values.len())];
            for value in values {
                let pad = " ".repeat(indent + 2);
                match value {
                    Value::Object(object) if !object.is_empty() => {
                        let mut iter = object.iter();
                        let (name, first) = iter.next().unwrap();
                        let first_lines = field(name, first, indent + 4, false);
                        lines.push(format!("{pad}- {}", &first_lines[0][indent + 4..]));
                        lines.extend(first_lines.into_iter().skip(1));
                        for (name, child) in iter {
                            lines.extend(field(name, child, indent + 4, false));
                        }
                    }
                    Value::Object(_) => lines.push(format!("{pad}-")),
                    Value::Array(nested) if nested.is_empty() => lines.push(format!("{pad}- [0]:")),
                    Value::Array(_) => {
                        let nested = field("", value, indent + 2, true);
                        lines.push(format!("{pad}- {}", &nested[0][indent + 4..]));
                        lines.extend(nested.into_iter().skip(1));
                    }
                    _ => lines.push(format!("{pad}- {}", scalar(value))),
                }
            }
            lines
        }
        _ => vec![format!("{prefix}: {}", scalar(value))],
    }
}

pub fn render(value: &Value) -> String {
    let lines = match value {
        Value::Object(object) => keyed(object, "", 0).unwrap_or_else(|| fields(object, 0)),
        Value::Array(values) if values.is_empty() => vec!["[]".to_owned()],
        Value::Array(_) => {
            let mut lines = field("", value, 0, false);
            lines[0] = lines[0][2..].to_owned();
            lines
        }
        Value::String(s) if s.starts_with('\u{feff}') => vec![quote(s)],
        _ => vec![scalar(value)],
    };
    format!("{}\n", lines.join("\n"))
}
