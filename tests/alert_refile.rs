//! A repository with open alerts never goes silent once its node closes. These run findings
//! through almanac's runtime, one store kept across scans as prod keeps it, the router, the real
//! skift tracker and a skift on loopback, because the store's memory of delivery ids is what can
//! drop a finding.
mod support;

use std::sync::Arc;
use std::time::Duration;

use almanac::clock::FakeClock;
use almanac::prelude::*;
use almanac::runtime::{Envelope, Ingest, Origin, Runtime};
use almanac::store::MemoryStore;
use almanac::testing::FakeTracker;
use brined_almanac::providers::{choose, open_nodes_from};
use brined_almanac::routing::{AnyTracker, ProjectTargets, Router};
use brined_almanac::skift_nodes::Nodes;
use brined_almanac::tiers::Tiers;
use brined_almanac::workflows::security_alerts::{
    Alert, AlertsClient, Coverage, OpenNodes, RepoRead, SecurityAlerts, Severity, Tick, findings,
};
use github::client::{Auth, GithubClient};
use serde_json::{Value, json};
use skift::SkiftTracker;
use support::api::Api;
use support::skift::Skift;
use time::OffsetDateTime;
use time::macros::{date, datetime};

const MORNING: OffsetDateTime = datetime!(2026-11-08 09:00 UTC);
const QUARTER_HOUR: Duration = Duration::from_secs(15 * 60);
const DAY: Duration = Duration::from_secs(24 * 3600);

fn slug(raw: &str) -> Slug {
    raw.parse().expect("slug")
}

/// Overdue from the first scan, with the given Dependabot alert numbers.
fn overdue(numbers: &[u64]) -> RepoRead {
    let alert = |number: &u64| Alert::Dependency {
        number: *number,
        severity: Severity::High,
        package: "toml".into(),
        manifest: "package-lock.json".into(),
        ghsa: "GHSA-aaaa-bbbb-cccc".into(),
        patched: None,
        created: date!(2026 - 10 - 01),
        url: "https://example.test/1".into(),
    };
    RepoRead {
        private: false,
        dependabot: Coverage::On(numbers.iter().map(alert).collect()),
        secrets: Coverage::On(vec![]),
    }
}

fn dependabot_off() -> RepoRead {
    RepoRead {
        private: false,
        dependabot: Coverage::Off,
        secrets: Coverage::On(vec![]),
    }
}

struct World {
    skift: Skift,
    store: Arc<MemoryStore>,
}

impl World {
    async fn new() -> World {
        World {
            skift: Skift::serve().await,
            store: Arc::default(),
        }
    }

    fn runtime(&self, tiers: &str, client: AlertsClient, open: OpenNodes) -> Runtime {
        let tracker: Arc<dyn Tracker> = Arc::new(Router::new(
            AnyTracker(Box::new(FakeTracker::default())),
            AnyTracker(Box::new(ProjectTargets(
                SkiftTracker::new(&self.skift.address).unwrap(),
            ))),
        ));
        let providers = Providers::new()
            .provide::<Tiers>(Arc::new(Tiers::parse(tiers, None).unwrap()))
            .provide::<AlertsClient>(Arc::new(client))
            .provide::<OpenNodes>(Arc::new(open))
            .provide::<dyn Tracker>(tracker);
        Runtime::new(vec![Box::new(SecurityAlerts)], providers)
            .in_mode(Mode::Live)
            .with_store(self.store.clone())
    }

    async fn ingest(&self, at: OffsetDateTime, found: Vec<(String, Value)>) -> Vec<Ingest> {
        let rt = self
            .runtime("", AlertsClient(None), OpenNodes(None))
            .with_clock(Arc::new(FakeClock::at(at)));
        let mut out = vec![];
        for (delivery_id, payload) in found {
            let envelope = Envelope {
                source: "scan".into(),
                delivery_id,
                kind: "security.alert.finding".into(),
                depth: 0,
                origin: Origin::Scan,
                payload,
            };
            out.push(rt.ingest(envelope).await.unwrap());
        }
        rt.settle().await.unwrap();
        out
    }

    /// One scan of `owner/sb` at `at`, filed through to skift.
    async fn scan(&self, at: OffsetDateTime, read: RepoRead) {
        let mut tick = Tick::new(vec![(slug("owner/sb"), Ok(read))]);
        let nodes = Nodes::new(&self.skift.address).unwrap();
        tick.skip_filed(&nodes, at.date()).await;
        self.ingest(at, tick.findings(at.date()).unwrap()).await;
    }

    /// The titles of the open nodes.
    fn open(&self) -> Vec<String> {
        self.skift
            .nodes()
            .iter()
            .filter(|n| n["status"] == "open")
            .map(|n| n["title"].as_str().unwrap().to_string())
            .collect()
    }

    fn close_all(&self, status: &str) {
        for node in self.skift.nodes() {
            if node["status"] == "open" {
                self.skift
                    .finish(node["reference"].as_str().unwrap(), status);
            }
        }
    }
}

#[tokio::test]
async fn a_closed_node_files_again_for_the_same_set_on_a_later_day() {
    type Read = fn() -> RepoRead;
    let cases: [(&str, Read); 3] = [
        ("done", || overdue(&[1, 2])),
        ("dropped", || overdue(&[1, 2])),
        ("done", dependabot_off),
    ];
    for (status, read) in cases {
        let w = World::new().await;
        w.scan(MORNING, read()).await;
        w.scan(MORNING + DAY, read()).await;
        assert_eq!(w.skift.nodes().len(), 1, "the open node holds it back");

        w.close_all(status);
        let next = MORNING + DAY + QUARTER_HOUR;
        w.scan(next, read()).await;
        assert_eq!(w.open().len(), 1, "{status}: it went silent");
        w.scan(next + QUARTER_HOUR, read()).await;
        assert_eq!(w.skift.nodes().len(), 2, "{status}");
    }
}

#[tokio::test]
async fn a_set_that_grew_and_was_fixed_back_files_again_when_its_node_closes() {
    let w = World::new().await;
    w.scan(MORNING, overdue(&[1])).await;
    w.scan(MORNING + DAY, overdue(&[1, 2])).await;
    assert_eq!(w.skift.nodes().len(), 1);
    w.close_all("done");
    w.scan(MORNING + DAY + QUARTER_HOUR, overdue(&[1])).await;
    assert_eq!(w.open().len(), 1);
}

#[tokio::test]
async fn a_node_closed_the_day_it_was_filed_waits_for_the_next_utc_day() {
    let w = World::new().await;
    w.scan(MORNING, overdue(&[1])).await;
    w.close_all("done");
    w.scan(datetime!(2026-11-08 23:59 UTC), overdue(&[1])).await;
    assert!(w.open().is_empty());
    w.scan(datetime!(2026-11-09 00:00 UTC), overdue(&[1])).await;
    assert_eq!(w.open().len(), 1);
}

#[tokio::test]
async fn a_changed_set_files_at_once_when_its_node_closes_the_same_day() {
    let w = World::new().await;
    w.scan(MORNING, overdue(&[1, 2])).await;
    w.close_all("done");
    w.scan(MORNING + QUARTER_HOUR, overdue(&[1])).await;
    assert_eq!(w.open().len(), 1);
}

#[tokio::test]
async fn alerts_left_open_on_purpose_file_at_most_once_a_day() {
    let w = World::new().await;
    for day in 0..3 {
        for scan in 0..20 {
            w.scan(MORNING + DAY * day + QUARTER_HOUR * scan, overdue(&[1]))
                .await;
            w.close_all("dropped");
        }
        assert_eq!(w.skift.nodes().len(), day as usize + 1);
    }
}

#[tokio::test]
async fn dropping_several_nodes_at_once_files_one() {
    let w = World::new().await;
    w.scan(MORNING, overdue(&[1])).await;
    let title = w.open().remove(0);
    for _ in 0..5 {
        w.skift.add_titled("sb", &title, None, &["almanac"]);
    }
    w.close_all("dropped");
    w.scan(MORNING + DAY, overdue(&[1])).await;
    w.scan(MORNING + DAY + QUARTER_HOUR, overdue(&[1])).await;
    assert_eq!(w.open().len(), 1);
}

#[tokio::test]
async fn a_finding_lost_on_the_way_to_skift_files_the_next_day() {
    let w = World::new().await;
    w.skift.refuse_writes(true);
    // Almanac gives a delivery up after five attempts, and each scan here makes one.
    for scan in 0..6 {
        w.scan(MORNING + QUARTER_HOUR * scan, overdue(&[1])).await;
    }
    w.skift.refuse_writes(false);
    w.scan(MORNING + QUARTER_HOUR * 6, overdue(&[1])).await;
    assert!(w.open().is_empty(), "almanac gave it up for the day");
    w.scan(MORNING + DAY, overdue(&[1])).await;
    assert_eq!(w.open().len(), 1);
}

// The rest goes through `scan` itself, with GitHub on loopback.

const TIERS: &str = r#"
[[repo]]
name = "owner/sb"
tiers = ["active"]

[[repo]]
name = "owner/other"
tiers = ["active"]
"#;

/// A GitHub where `owner/sb` has these alerts open and `owner/other` has none.
async fn github(numbers: &[u64]) -> Api {
    let api = Api::serve(vec![]).await;
    for repo in ["owner/sb", "owner/other"] {
        api.route(&format!("/repos/{repo}"), json!({"private": false}));
        api.route(&format!("/repos/{repo}/vulnerability-alerts"), json!(""));
        api.route(
            &format!("/repos/{repo}/secret-scanning/alerts?state=open&per_page=100"),
            json!([]),
        );
        alerts(&api, repo, &[]);
    }
    alerts(&api, "owner/sb", numbers);
    api
}

fn alerts(api: &Api, repo: &str, numbers: &[u64]) {
    let raw = include_str!("fixtures/security_alerts/dependabot_alert.json");
    let one = |number: &u64| {
        let mut alert: Value = serde_json::from_str(raw).unwrap();
        alert["number"] = json!(number);
        alert["created_at"] = json!("2020-01-01T00:00:00Z");
        alert
    };
    api.route(
        &format!("/repos/{repo}/dependabot/alerts?state=open&per_page=100"),
        numbers.iter().map(one).collect(),
    );
}

impl World {
    /// One scheduled scan, with the open-node reader the environment would choose.
    async fn backfill(&self, api: &Api) {
        let env = |key: &str| match key {
            "DATABASE_URL" => Some("postgres://db".to_string()),
            "SKIFT_ADDRESS" => Some(self.skift.address.clone()),
            _ => None,
        };
        let open = open_nodes_from(&choose(env).unwrap()).unwrap();
        let client = GithubClient::new(api.origin.clone(), Auth::Token("t".into())).read_only();
        let rt = self.runtime(TIERS, AlertsClient(Some(client)), open);
        rt.backfill(None).await.unwrap();
        rt.settle().await.unwrap();
    }
}

#[tokio::test]
async fn the_scan_files_nothing_more_while_a_node_is_open() {
    let w = World::new().await;
    let api = github(&[1]).await;
    w.backfill(&api).await;
    assert_eq!(w.open().len(), 1);
    alerts(&api, "owner/sb", &[1, 2]);
    w.backfill(&api).await;
    assert_eq!(w.skift.nodes().len(), 1, "{:?}", w.open());
}

/// The first scan after a deploy: the store holds the undated id of a set filed before it.
#[tokio::test]
async fn an_id_seen_before_ids_were_dated_does_not_hold_a_set_back() {
    let w = World::new().await;
    let reads = [(slug("owner/sb"), overdue(&[1]))];
    let before = findings(&reads, MORNING.date()).unwrap();
    assert_eq!(w.ingest(MORNING, before).await, [Ingest::Queued]);
    let api = github(&[1]).await;
    w.backfill(&api).await;
    assert_eq!(w.skift.nodes().len(), 1, "the open node holds it back");
    w.close_all("done");
    w.backfill(&api).await;
    assert_eq!(w.open().len(), 1);
}

/// Every overdue repository is archived, and `backfill` unwraps the scan's result.
#[tokio::test]
async fn an_archived_project_files_nothing_and_does_not_fail_the_scan() {
    let w = World::new().await;
    w.skift.archive("sb");
    w.skift.archive("other");
    let api = github(&[1]).await;
    alerts(&api, "owner/other", &[1]);
    w.backfill(&api).await;
    assert_eq!(w.skift.count("ApplyPatch"), 0);
}

#[tokio::test]
async fn an_archived_project_holds_back_only_its_own_task() {
    let cases = [
        ("sb", vec!["owner/other@", "coverage@"]),
        ("brined-almanac", vec!["owner/sb@", "owner/other@"]),
    ];
    for (archived, expected) in cases {
        let w = World::new().await;
        w.skift.archive(archived);
        let mut tick = Tick::new(vec![
            (slug("owner/sb"), Ok(overdue(&[1]))),
            (slug("owner/other"), Ok(overdue(&[1]))),
            (slug("owner/quiet"), Ok(dependabot_off())),
        ]);
        let nodes = Nodes::new(&w.skift.address).unwrap();
        tick.skip_filed(&nodes, MORNING.date()).await;
        let found = tick.findings(MORNING.date()).unwrap();
        assert_eq!(found.len(), 2, "{archived}: {found:?}");
        for ((id, _), wanted) in found.iter().zip(expected) {
            let prefix = format!("scan:security-alerts/{wanted}");
            assert!(id.starts_with(&prefix), "{archived}: {id}");
        }
    }
}
