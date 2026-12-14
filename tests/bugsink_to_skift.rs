//! bugsink-issues with the destination set to skift: a Bugsink issue files a node, and resolve-on-close
//! reads finished nodes beside closed GitHub issues, through almanac's runtime, the router, the
//! real skift tracker and a skift on loopback.

mod support;

use std::sync::Arc;

use almanac::prelude::*;
use almanac::runtime::Runtime;
use almanac::store::MemoryStore;
use brined_almanac::bugsink::Dsn;
use brined_almanac::cutover::{Bugsink, Github};
use brined_almanac::routing::{AnyTracker, ProjectTargets, Router};
use brined_almanac::skift_nodes::Nodes;
use brined_almanac::workflows;
use brined_almanac::workflows::bugsink_issues::{BugsinkReader, Destination, Reading};
use github::tracker::GithubIssues;
use serde_json::{Value, json};
use skift::SkiftTracker;
use support::Fixture;
use support::api::Api;
use support::skift::Skift;

const ID: &str = "6f0f6d2a-3a55-4a47-9d1c-0d9c3a1b7e01";
const INGESTED: &str = "2026-11-10T03:12:13.710632Z";
const LIST: &str = "/api/canonical/0/issues/?project=7&state=open";
const BRINEWORKS_ISSUES: &str =
    "/repos/technicalpickles/brineworks/issues?labels=almanac&state=all&per_page=100&page=1";
const PICKLECLAW_ISSUES: &str =
    "/repos/technicalpickles/pickleclaw/issues?labels=almanac&state=all&per_page=100&page=1";
const OLD_ISSUE_CREATED: &str = "2026-11-05T09:00:00Z";
const CLOSED_AT: &str = "2026-12-12T09:00:00Z";

/// One open Bugsink issue that files, and the answers its scan reads.
async fn bugsink() -> Api {
    let api = Api::serve(vec![(
        LIST,
        json!({"next": null, "results": [{
            "id": ID,
            "friendly_id": "BRENT-12",
            "first_seen": INGESTED,
            "last_seen": INGESTED,
            "digested_event_count": 5,
            "calculated_value": "boom",
            "is_resolved": false,
            "is_muted": false,
        }]}),
    )])
    .await;
    api.route(
        &format!("/api/canonical/0/issues/{ID}/tags/"),
        json!({"next": null, "results": [
            {"key": "service", "value": "brineworks", "count": 5},
            {"key": "tool", "value": "triage_apply", "count": 5},
            {"key": "class", "value": "approval-timeout", "count": 5},
            {"key": "surface", "value": "telegram", "count": 5},
            {"key": "session", "value": "a1b2c3d4e5f6", "count": 5},
        ]}),
    );
    api.route(
        &format!("/api/canonical/0/issue-history/?issue={ID}"),
        json!({"next": null, "results": [{"kind": "first_seen", "timestamp": "2026-11-09T20:00:00Z"}]}),
    );
    api.route(
        &format!("/api/canonical/0/events/?issue={ID}"),
        json!({"next": null, "results": [{"timestamp": "2026-10-30T15:54:40.045000Z", "ingested_at": INGESTED}]}),
    );
    api.route("/api/canonical/0/issue-comments/", json!({}));
    for action in ["resolve", "mute-until"] {
        api.route(
            &format!("/api/canonical/0/issues/{ID}/{action}/"),
            json!({}),
        );
    }
    api
}

/// An almanac issue on GitHub from before the flip, which links the Bugsink issue.
fn old_issue(closed: Option<&str>) -> Value {
    json!({
        "html_url": "https://github.com/example/repo/issues/7",
        "number": 7,
        "state": if closed.is_some() { "closed" } else { "open" },
        "state_reason": closed.map(|_| "completed"),
        "created_at": OLD_ISSUE_CREATED,
        "closed_at": closed,
        "body": format!("```text\nservice: brineworks\ntool: triage_apply\nclass: approval-timeout\nbugsink: http://bugsink.example/issues/issue/{ID}/event/last/\n\nreason:\nboom\n```\n"),
    })
}

fn on_github(api: &Api, issues: Vec<Value>) {
    api.route(BRINEWORKS_ISSUES, Value::Array(issues));
    api.route(PICKLECLAW_ISSUES, json!([]));
}

fn dsn(api: &Api) -> Dsn {
    format!(
        "http://0123abcd@{}/7",
        api.origin.trim_start_matches("http://")
    )
    .parse()
    .unwrap()
}

struct World {
    fx: Fixture,
    api: Api,
    skift: Skift,
    /// Stands in for GitHub as a place to file. Skift scans must post nothing to it.
    filing_github: Api,
    /// One store for every daemon of a test, as prod keeps one across a deploy: a delivery id a
    /// GitHub scan admitted is still seen when the next daemon scans for skift.
    store: Arc<MemoryStore>,
}

impl World {
    async fn new() -> World {
        World {
            fx: Fixture::new(),
            api: bugsink().await,
            skift: Skift::serve().await,
            filing_github: Api::serve(vec![
                (
                    "/repos/technicalpickles/brineworks/issues?state=all&labels=almanac&per_page=100",
                    json!([]),
                ),
                ("/repos/technicalpickles/brineworks/issues", json!({})),
            ])
            .await,
            store: Arc::default(),
        }
    }

    /// A daemon on the shared store, with the router sending `task:` targets to skift.
    fn runtime(&self, with_github: bool) -> Runtime {
        self.runtime_to(Destination::Skift, with_github)
    }

    fn runtime_to(&self, destination: Destination, with_github: bool) -> Runtime {
        let tracker: Arc<dyn Tracker> = Arc::new(Router::new(
            AnyTracker(Box::new(GithubIssues::new(
                self.filing_github.origin.clone(),
                "gh-token",
            ))),
            AnyTracker(Box::new(ProjectTargets(
                SkiftTracker::new(&self.skift.address).unwrap(),
            ))),
        ));
        let reader = BugsinkReader(Some(Reading {
            bugsink: Bugsink::new(&dsn(&self.api), "api-token".into()),
            github: with_github.then(|| Github::at(self.api.origin.clone(), "gh-token".into())),
            live: true,
            destination,
            skift: (destination == Destination::Skift)
                .then(|| Nodes::new(&self.skift.address).unwrap()),
        }));
        Runtime::new(workflows::all(), self.fx.reading(tracker, reader))
            .in_mode(Mode::Live)
            .with_store(self.store.clone())
    }

    /// A scan before the flip, which files a GitHub issue.
    async fn scan_github(&self) {
        let rt = self.runtime_to(Destination::Github, true);
        rt.backfill(None).await.unwrap();
        rt.settle().await.unwrap();
    }

    async fn scan(&self, with_github: bool) -> u64 {
        let rt = self.runtime(with_github);
        let found = rt.backfill(None).await.unwrap().found;
        rt.settle().await.unwrap();
        found as u64
    }

    fn changes(&self) -> Vec<String> {
        self.api.posts().into_iter().map(|p| p.target).collect()
    }
}

fn resolved() -> Vec<String> {
    vec![
        "/api/canonical/0/issue-comments/".to_string(),
        format!("/api/canonical/0/issues/{ID}/resolve/"),
    ]
}

fn muted() -> Vec<String> {
    vec![
        "/api/canonical/0/issue-comments/".to_string(),
        format!("/api/canonical/0/issues/{ID}/mute-until/"),
    ]
}

#[tokio::test]
async fn a_bugsink_issue_files_a_node_and_a_rerun_files_nothing_new() {
    let w = World::new().await;
    on_github(&w.api, vec![]);
    assert_eq!(w.scan(true).await, 1);

    let nodes = w.skift.nodes();
    assert_eq!(nodes.len(), 1);
    assert_eq!(nodes[0]["reference"], "brineworks#1");
    let labels: Vec<&str> = nodes[0]["labels"]
        .as_array()
        .unwrap()
        .iter()
        .map(|l| l.as_str().unwrap())
        .collect();
    assert!(labels.contains(&"almanac"), "{labels:?}");
    assert!(labels.contains(&"untrusted-input"), "{labels:?}");
    assert!(
        labels.iter().any(|l| l.starts_with("almanac-key:")),
        "{labels:?}"
    );
    let body = nodes[0]["body"].as_str().unwrap();
    assert!(
        body.contains(&format!("/issues/issue/{ID}/event/last/")),
        "{body}"
    );
    assert!(
        w.filing_github.posts().is_empty(),
        "nothing files to GitHub"
    );

    // A daemon again on the same store: the delivery was seen, so nothing is queued or filed.
    let rt = w.runtime(true);
    let again = rt.backfill(None).await.unwrap();
    assert_eq!((again.unchanged, again.queued), (1, 0));
    rt.settle().await.unwrap();
    assert_eq!(w.skift.nodes().len(), 1);
    assert!(
        w.changes().is_empty(),
        "an open node changes nothing in Bugsink"
    );
}

/// The deploy that flips the setting keeps the store, so every open report's GitHub delivery id is
/// already seen. The skift filing has to be a delivery of its own.
#[tokio::test]
async fn the_flip_files_a_node_for_a_report_already_filed_to_github() {
    let w = World::new().await;
    on_github(&w.api, vec![]);
    w.scan_github().await;
    assert_eq!(w.filing_github.posts().len(), 1);
    assert!(w.skift.nodes().is_empty());

    w.scan(true).await;
    assert_eq!(w.skift.nodes().len(), 1);
    assert_eq!(
        w.filing_github.posts().len(),
        1,
        "and nothing more to GitHub"
    );
}

#[tokio::test]
async fn a_pickleclaw_failure_files_into_the_pickleclaw_project() {
    let w = World::new().await;
    on_github(&w.api, vec![]);
    w.api.route(
        &format!("/api/canonical/0/issues/{ID}/tags/"),
        json!({"next": null, "results": [
            {"key": "service", "value": "gog", "count": 5},
            {"key": "tool", "value": "mail", "count": 5},
            {"key": "class", "value": "approval-timeout", "count": 5},
        ]}),
    );
    w.scan(true).await;
    assert_eq!(w.skift.nodes()[0]["reference"], "pickleclaw#1");
}

#[tokio::test]
async fn completing_the_node_resolves_the_bugsink_issue_and_files_nothing() {
    let w = World::new().await;
    on_github(&w.api, vec![]);
    w.scan(true).await;
    w.skift.finish("brineworks#1", "done");

    assert_eq!(w.scan(true).await, 0);
    assert_eq!(w.changes(), resolved());
    let comment = &w.api.posts()[0].body;
    assert!(comment.contains("brineworks#1"), "{comment}");
    assert_eq!(w.skift.nodes().len(), 1);
}

#[tokio::test]
async fn dropping_the_node_mutes_the_bugsink_issue() {
    let w = World::new().await;
    on_github(&w.api, vec![]);
    w.scan(true).await;
    w.skift.finish("brineworks#1", "dropped");

    assert_eq!(w.scan(true).await, 0);
    assert_eq!(w.changes(), muted());
    let wake: Value = serde_json::from_str(&w.api.posts()[1].body).unwrap();
    assert_eq!(wake["gte_threshold"], 50);
}

#[tokio::test]
async fn a_node_dropped_after_the_issue_woke_is_not_muted_again() {
    let w = World::new().await;
    on_github(&w.api, vec![]);
    w.scan(true).await;
    w.skift.finish("brineworks#1", "dropped");
    // Woken after the node was filed: skift gives no drop time, so the node's creation time stands
    // in for it and the wake is respected.
    w.api.route(
        &format!("/api/canonical/0/issue-history/?issue={ID}"),
        json!({"next": null, "results": [
            {"kind": "unmuted", "timestamp": "2026-12-12T00:00:00Z"},
            {"kind": "muted", "timestamp": "2026-12-11T10:00:00Z"},
            {"kind": "first_seen", "timestamp": "2026-11-09T20:00:00Z"},
        ]}),
    );
    w.scan(true).await;
    assert!(w.changes().is_empty());
}

/// The state right after the flip: the old GitHub issue is open, and the first skift scan files a
/// node for the same Bugsink issue beside it. Returns the world with both in place.
async fn after_the_flip() -> World {
    let w = World::new().await;
    on_github(&w.api, vec![old_issue(None)]);
    w.scan_github().await;
    assert_eq!(
        w.filing_github.posts().len(),
        1,
        "the report was filed to GitHub first"
    );
    assert_eq!(
        w.scan(true).await,
        1,
        "the node is filed beside the open issue"
    );
    assert!(w.changes().is_empty());
    w
}

#[tokio::test]
async fn closing_the_old_issue_first_resolves_nothing_and_completing_the_node_then_does() {
    let w = after_the_flip().await;
    on_github(&w.api, vec![old_issue(Some(CLOSED_AT))]);
    w.scan(true).await;
    assert!(w.changes().is_empty(), "the newer node is still open");

    w.skift.finish("brineworks#1", "done");
    w.scan(true).await;
    assert_eq!(w.changes(), resolved());
    assert!(w.api.posts()[0].body.contains("brineworks#1"));
}

#[tokio::test]
async fn completing_the_node_first_resolves_and_the_old_issue_closing_later_changes_nothing() {
    let w = after_the_flip().await;
    w.skift.finish("brineworks#1", "done");
    w.scan(true).await;
    assert_eq!(w.changes(), resolved());

    // Bugsink no longer lists the resolved issue as open, so the later close has nothing to act on.
    w.api.route(LIST, json!({"next": null, "results": []}));
    on_github(&w.api, vec![old_issue(Some(CLOSED_AT))]);
    w.scan(true).await;
    assert_eq!(w.changes().len(), 2);
}

#[tokio::test]
async fn a_dropped_node_mutes_even_when_the_old_issue_closed_as_completed() {
    let w = after_the_flip().await;
    w.skift.finish("brineworks#1", "dropped");
    on_github(&w.api, vec![old_issue(Some(CLOSED_AT))]);
    w.scan(true).await;
    assert_eq!(w.changes(), muted());
}

#[tokio::test]
async fn a_failed_read_of_skift_resolves_nothing_even_when_an_old_issue_is_closed() {
    let w = after_the_flip().await;
    on_github(&w.api, vec![old_issue(Some(CLOSED_AT))]);
    w.skift.break_listing(true);
    w.scan(true).await;
    assert!(
        w.changes().is_empty(),
        "without the node, the closed old issue would have resolved the Bugsink issue"
    );
}

#[tokio::test]
async fn a_failed_read_of_github_resolves_nothing_even_when_a_node_is_done() {
    let w = after_the_flip().await;
    w.skift.finish("brineworks#1", "done");
    w.api.route(BRINEWORKS_ISSUES, json!({"message": "down"}));
    w.scan(true).await;
    assert!(w.changes().is_empty());
}
#[tokio::test]
async fn without_a_github_token_the_nodes_alone_decide() {
    let w = World::new().await;
    w.scan(false).await;
    w.skift.finish("brineworks#1", "done");
    w.scan(false).await;
    assert_eq!(w.changes(), resolved());
}

#[tokio::test]
async fn a_node_whose_regressions_line_is_not_a_count_never_resolves() {
    let w = World::new().await;
    on_github(&w.api, vec![]);
    w.scan(true).await;
    let mut node = w.skift.nodes()[0].clone();
    node["body"] = json!(
        node["body"]
            .as_str()
            .unwrap()
            .replace("\nbugsink:", "\nregressions: many\nbugsink:")
    );
    let linked = brined_almanac::skift_nodes::linked_from("brineworks", &node)
        .unwrap()
        .unwrap();
    assert_eq!(linked.generation, None);
    assert_eq!(linked.issue, ID);
}

#[tokio::test]
async fn text_after_the_header_cannot_name_another_bugsink_issue() {
    let w = World::new().await;
    on_github(&w.api, vec![]);
    w.scan(true).await;
    let mut node = w.skift.nodes()[0].clone();
    let other = "11111111-aaaa-4aaa-8aaa-000000000009";
    node["body"] = json!(format!(
        "{}\nbugsink: http://x/issues/issue/{other}/event/last/",
        node["body"].as_str().unwrap()
    ));
    let linked = brined_almanac::skift_nodes::linked_from("brineworks", &node)
        .unwrap()
        .unwrap();
    assert_eq!(linked.issue, ID);
}

#[tokio::test]
async fn a_rerun_after_the_flip_files_nothing_more_to_either_side() {
    let w = after_the_flip().await;
    w.scan(true).await;
    w.scan(true).await;
    assert_eq!(w.skift.nodes().len(), 1);
    assert_eq!(w.filing_github.posts().len(), 1);
    assert!(w.changes().is_empty());
}

/// Rolling back to GitHub: the store has seen the GitHub delivery id of every report filed before
/// the flip, so those are not filed again. A regression that arrived after the flip was only ever
/// delivered to skift, so it does get its GitHub issue.
#[tokio::test]
async fn rolling_back_to_github_refiles_only_what_github_never_saw() {
    let w = after_the_flip().await;
    w.scan_github().await;
    assert_eq!(
        w.filing_github.posts().len(),
        1,
        "the first report is not filed again"
    );

    w.api.route(
        &format!("/api/canonical/0/issue-history/?issue={ID}"),
        json!({"next": null, "results": [
            {"kind": "regressed", "timestamp": "2026-12-12T00:00:00Z"},
            {"kind": "resolved", "timestamp": "2026-12-11T12:00:00Z"},
            {"kind": "first_seen", "timestamp": "2026-11-09T20:00:00Z"},
        ]}),
    );
    w.scan(true).await;
    assert_eq!(w.skift.nodes().len(), 2, "the regression files a node");
    w.scan_github().await;
    assert_eq!(
        w.filing_github.posts().len(),
        2,
        "and a GitHub issue after the rollback"
    );
}
