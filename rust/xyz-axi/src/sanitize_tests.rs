use crate::sanitize::plain_text;

// The approved CLI contract requires a UTF-8 preflight without changing normal transcript text.
#[test]
fn preserves_plain_multilingual_transcript() {
    assert_eq!(
        plain_text("今天的节目\nHello, world!"),
        "今天的节目\nHello, world!"
    );
}

// The existing sanitizer strips terminal escapes and normalizes line endings.
#[test]
fn removes_terminal_sequences_and_controls() {
    assert_eq!(
        plain_text("标题\u{1b}[31m红色\u{1b}[0m\r\n下一行\u{7}"),
        "标题红色\n下一行"
    );
    assert_eq!(
        plain_text("链接\u{1b}]8;;https://example.com\u{7}正文\u{1b}]8;;\u{1b}\\"),
        "链接正文"
    );
}
