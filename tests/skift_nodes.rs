//! The node reader: what a node's status, body and creation time become.
mod support;

use brined_almanac::cutover::{Reason, Standing};
use brined_almanac::skift_nodes::{Nodes, linked_from};
use serde_json::{Value, json};
use support::skift::Skift;
use time::macros::datetime;

const ID: &str = "6f0f6d2a-3a55-4a47-9d1c-0d9c3a1b7e01";

fn body(regressions: Option<&str>) -> String {
    let line = regressions.map_or(String::new(), |r| format!("regressions: {r}\n"));
    format!(
        "```text\nservice: brineworks\ntool: t\nclass: c\n{line}bugsink: http://bugsink.example/issues/issue/{ID}/event/last/\n\nreason:\nboom\n```"
    )
}

fn node(status: &str, body: Value) -> Value {
    json!({"number": "3", "status": status, "created_at": "2026-12-11T09:00:00Z", "body": body, "labels": ["almanac"]})
}

#[test]
fn done_is_completed_dropped_is_not_planned_and_open_is_open() {
    let at = datetime!(2026-12-11 09:00 UTC);
    let read = |status| {
        linked_from("brineworks", &node(status, json!(body(None))))
            .unwrap()
            .unwrap()
    };
    assert_eq!(
        read("done").standing,
        Standing::Closed {
            reason: Some(Reason::Completed),
            at
        }
    );
    assert_eq!(
        read("dropped").standing,
        Standing::Closed {
            reason: Some(Reason::NotPlanned),
            at
        }
    );
    assert_eq!(read("open").standing, Standing::Open);
    let linked = read("done");
    assert_eq!(
        (
            linked.issue.as_str(),
            linked.number,
            linked.generation,
            linked.url.as_str()
        ),
        (ID, 3, Some(0), "brineworks#3")
    );
    assert_eq!(linked.created_at, at);
}

#[test]
fn a_regressions_line_gives_the_generation() {
    let read = |r| {
        linked_from("brineworks", &node("open", json!(body(r))))
            .unwrap()
            .unwrap()
    };
    assert_eq!(
        read(Some("2 (came back after being resolved)")).generation,
        Some(2)
    );
    assert_eq!(read(Some("lots")).generation, None);
}

#[test]
fn a_node_that_links_no_bugsink_issue_is_not_linked() {
    for b in [json!("just a task"), json!(null)] {
        assert!(
            linked_from("brineworks", &node("done", b))
                .unwrap()
                .is_none()
        );
    }
}

#[test]
fn a_node_with_no_readable_time_or_number_fails_the_read() {
    let mut bad = node("done", json!(body(None)));
    bad["created_at"] = json!("yesterday");
    assert!(linked_from("brineworks", &bad).is_err());
    let mut bad = node("done", json!(body(None)));
    bad["number"] = json!(null);
    assert!(linked_from("brineworks", &bad).is_err());
}

#[tokio::test]
async fn every_page_is_read_and_a_failed_page_fails_the_read() {
    let skift = Skift::serve().await;
    // 120 nodes, so the listing needs a second page of the reader's 100.
    for n in 0..120 {
        let body = body(None).replace(ID, &format!("11111111-aaaa-4aaa-8aaa-{n:012}"));
        skift.add("brineworks", &body, &["almanac"]);
    }
    skift.add("brineworks", "not a bugsink node", &["almanac"]);
    skift.add("brineworks", &body(None), &["something-else"]);
    let nodes = Nodes::new(&skift.address).unwrap();
    assert_eq!(nodes.linked("brineworks").await.unwrap().len(), 120);
    assert_eq!(skift.count("ListNodes"), 2);
    assert!(nodes.linked("pickleclaw").await.unwrap().is_empty());
    skift.break_listing(true);
    assert!(nodes.linked("brineworks").await.is_err());
}
