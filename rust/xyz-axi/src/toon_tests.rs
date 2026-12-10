use crate::toon::render;
use serde_json::json;

// The approved CLI contract requires TOON and JSON representations of episode data to agree.
#[test]
fn episode_rows_are_rendered_as_a_table() {
    let value = json!({"rows": [{"eid": "ep-a", "title": "First episode"}, {"eid": "ep-b", "title": "A show"}]});
    assert_eq!(
        render(&value),
        "rows[2]{eid,title}:\n  ep-a,First episode\n  ep-b,A show\n"
    );
}

// The approved TOON output preserves strings that resemble data or contain syntax.
#[test]
fn strings_keep_their_types_and_punctuation() {
    let value = json!({"cursor": "123", "description": "节目,第一集", "title": "true"});
    assert_eq!(
        render(&value),
        "cursor: \"123\"\ndescription: \"节目,第一集\"\ntitle: \"true\"\n"
    );
}

// The existing TOON 4.4 examples include nested primitive arrays and control bytes.
#[test]
fn nested_arrays_and_control_characters_follow_toon() {
    let value = json!({"pairs": [["a", "b"], ["c,d", "e:f", "true"]]});
    assert_eq!(
        render(&value),
        "pairs[2]:\n  - [2]: a,b\n  - [3]: \"c,d\",\"e:f\",\"true\"\n"
    );
    assert_eq!(render(&json!("\u{8}\u{c}")), "\"\\u0008\\u000c\"\n");
}

// The existing TOON 4.4 number examples preserve numbers, not quoted strings.
#[test]
fn renders_integral_floats_and_small_numbers() {
    assert_eq!(render(&json!(1.0)), "1\n");
    assert_eq!(render(&json!(-0.0)), "0\n");
    assert_eq!(render(&json!(0.0000001)), "1e-7\n");
    assert_eq!(render(&json!(0.000001)), "0.000001\n");
}
