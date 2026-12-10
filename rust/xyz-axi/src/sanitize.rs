pub fn plain_text(raw: &str) -> String {
    if !raw
        .bytes()
        .any(|b| (b < 32 && b != b'\n' && b != b'\t') || b == 0x7f || b == 0xc2)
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
        if !c.is_control() || c == '\n' || c == '\t' {
            out.push(c);
        }
        i += c.len_utf8();
    }
    out
}
