use serde_json::Value;

pub struct Pages {
    pub entries: Vec<Value>,
    pub next: Option<Value>,
    pub pages: usize,
    pub stop: &'static str,
}

pub fn collect<F>(
    initial: Option<Value>,
    budget: usize,
    mut fetch: F,
) -> Result<Pages, &'static str>
where
    F: FnMut(Option<&Value>) -> Result<Value, &'static str>,
{
    if !(1..=8).contains(&budget) {
        return Err("INVALID_PAGE_BUDGET");
    }
    let mut cursor = initial;
    let mut seen = Vec::new();
    if let Some(value) = &cursor {
        seen.push(value.clone());
    }
    let mut entries = Vec::new();
    for page in 1..=budget {
        let root = fetch(cursor.as_ref())?;
        let data = root.get("data").ok_or("INVALID_RESPONSE")?;
        let (items, next) = if let Some(items) = data.as_array() {
            (items, root.get("loadMoreKey"))
        } else if root.get("loadMoreKey").is_none() {
            (
                data.get("data")
                    .and_then(Value::as_array)
                    .ok_or("INVALID_RESPONSE")?,
                data.get("loadMoreKey"),
            )
        } else {
            return Err("INVALID_RESPONSE");
        };
        let next = match next {
            None | Some(Value::Null) => None,
            Some(Value::String(value)) if value.trim().is_empty() => None,
            Some(value) => Some(value.clone()),
        };
        entries.extend(items.iter().cloned());
        let Some(next) = next else {
            return Ok(Pages {
                entries,
                next: None,
                pages: page,
                stop: "complete",
            });
        };
        if seen.contains(&next) {
            return Ok(Pages {
                entries,
                next: None,
                pages: page,
                stop: "cursor_loop",
            });
        }
        if page == budget {
            return Ok(Pages {
                entries,
                next: Some(next),
                pages: page,
                stop: "budget",
            });
        }
        seen.push(next.clone());
        cursor = Some(next);
    }
    unreachable!()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn approved_recommendations_continue_after_empty_page() {
        let mut calls = 0;
        let pages = collect(None, 2, |cursor| {
            calls += 1;
            if cursor.is_none() {
                Ok(json!({"data":[],"loadMoreKey":"page-two"}))
            } else {
                assert_eq!(cursor, Some(&json!("page-two")));
                Ok(json!({"data":[{"eid":"ep-a"}]}))
            }
        })
        .unwrap();
        assert_eq!(calls, 2);
        assert_eq!(pages.entries, [json!({"eid":"ep-a"})]);
        assert_eq!(pages.stop, "complete");
    }

    #[test]
    fn approved_recommendations_stop_cursor_loop_without_extra_request() {
        let mut calls = 0;
        let pages = collect(None, 8, |_| {
            calls += 1;
            Ok(json!({"data":[{"eid":"ep-a","title":"First episode"}], "loadMoreKey":"same-cursor"}))
        }).unwrap();
        assert_eq!(calls, 2);
        assert_eq!(pages.stop, "cursor_loop");
        assert_eq!(pages.pages, 2);
        assert_eq!(pages.next, None);
        assert_eq!(pages.entries.len(), 2);
    }

    #[test]
    fn approved_recommendations_stop_at_eight_pages() {
        let mut calls = 0;
        let pages = collect(None, 8, |_| {
            calls += 1;
            Ok(json!({"data":[{"eid":"ep-a","title":"First episode"}], "loadMoreKey":format!("page-{calls}")}))
        }).unwrap();
        assert_eq!(calls, 8);
        assert_eq!(pages.stop, "budget");
        assert_eq!(pages.pages, 8);
        assert_eq!(pages.next, Some(json!("page-8")));
    }
}
