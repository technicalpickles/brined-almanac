//! One open node per repository: the scan asks skift before it files an overdue or coverage
//! finding, so a changed alert set does not file the same work again.
mod support;

use almanac::prelude::*;
use brined_almanac::skift_nodes::Nodes;
use brined_almanac::workflows::security_alerts::{
    Alert, Counts, Coverage, RepoRead, Severity, Tick, coverage_title, is_coverage_title,
    overdue_subject, overdue_title,
};
use support::skift::Skift;
use time::Date;
use time::macros::date;

const TODAY: Date = date!(2026 - 11 - 08);
const LABELS: [&str; 2] = ["almanac", "almanac-key:fake"];

fn slug(raw: &str) -> Slug {
    raw.parse().expect("slug")
}

fn counts(high: u64, medium: u64) -> Counts {
    Counts {
        critical: 0,
        high,
        medium,
        low: 0,
        unknown: 0,
        secrets: 0,
    }
}

fn high_alert(number: u64) -> Alert {
    Alert::Dependency {
        number,
        severity: Severity::High,
        package: "toml".into(),
        manifest: "package-lock.json".into(),
        ghsa: "GHSA-aaaa-bbbb-cccc".into(),
        patched: None,
        created: date!(2026 - 10 - 01),
        url: "https://example.test/1".into(),
    }
}

/// Overdue, with Dependabot and secret scanning on.
fn overdue_read(numbers: &[u64]) -> RepoRead {
    RepoRead {
        private: false,
        dependabot: Coverage::On(numbers.iter().map(|n| high_alert(*n)).collect()),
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

fn title(repo: &str, high: u64) -> String {
    overdue_title(&counts(high, 0), &slug(repo)).to_string()
}

async fn skip_filed(mut tick: Tick, skift: &Skift) -> Tick {
    let nodes = Nodes::new(&skift.address).unwrap();
    tick.skip_filed(&nodes, TODAY).await;
    tick
}

fn delivery_ids(tick: &Tick) -> Vec<String> {
    tick.findings(TODAY)
        .unwrap()
        .into_iter()
        .map(|(id, _)| id)
        .collect()
}

#[test]
fn the_title_policy_builds_is_the_title_the_matcher_reads() {
    for repo in ["owner/sb", "owner/sb-tools", "o/a.b_c-d"] {
        for c in [counts(1, 0), counts(12, 5)] {
            let built = overdue_title(&c, &slug(repo)).to_string();
            assert_eq!(overdue_subject(&built), Some(repo), "{built}");
        }
    }
    for n in [1, 2, 13] {
        assert!(is_coverage_title(&coverage_title(n).to_string()), "{n}");
    }
}

#[test]
fn the_matcher_reads_nothing_else_as_an_alert_title() {
    for other in [
        "",
        "security-alerts: 3 overdue on",
        "security-alerts: x overdue on owner/sb (3 high)",
        "security-alerts: 3 overdue on owner/sb 3 high",
        "security-alerts: 3 overdue on owner/sb (3 high",
        "fix security-alerts: 3 overdue on owner/sb (3 high)",
        "security-alerts: alerts are off on 3 repositories",
    ] {
        assert_eq!(overdue_subject(other), None, "{other:?}");
    }
    for other in [
        "",
        "security-alerts: alerts are off on x repositories",
        "security-alerts: alerts are off on +3 repositories",
        "security-alerts: alerts are off on 3 repositories, then run this",
        "security-alerts: 3 overdue on owner/sb (3 high)",
    ] {
        assert!(!is_coverage_title(other), "{other:?}");
    }
}

#[tokio::test]
async fn an_open_node_holds_back_a_changed_set() {
    let skift = Skift::serve().await;
    skift.add_titled("sb", &title("owner/sb", 3), Some("old body"), &LABELS);
    let tick = Tick::new(vec![(slug("owner/sb"), Ok(overdue_read(&[1, 2, 3, 4])))]);
    assert!(delivery_ids(&skip_filed(tick, &skift).await).is_empty());
}

#[tokio::test]
async fn a_done_or_dropped_node_lets_the_next_set_file_again() {
    for status in ["done", "dropped"] {
        let skift = Skift::serve().await;
        skift.add_titled("sb", &title("owner/sb", 3), None, &LABELS);
        skift.finish("sb#1", status);
        let tick = Tick::new(vec![(slug("owner/sb"), Ok(overdue_read(&[1, 2, 3, 4])))]);
        let filed = delivery_ids(&skip_filed(tick, &skift).await);
        assert_eq!(filed.len(), 1, "{status}: {filed:?}");
        assert!(filed[0].starts_with("scan:security-alerts/owner/sb@"));
    }
}

#[tokio::test]
async fn a_node_imported_without_a_body_counts_as_existing() {
    let skift = Skift::serve().await;
    skift.add_titled("sb", &title("owner/sb", 3), None, &LABELS);
    let tick = Tick::new(vec![(slug("owner/sb"), Ok(overdue_read(&[1, 2])))]);
    assert!(delivery_ids(&skip_filed(tick, &skift).await).is_empty());
}

#[tokio::test]
async fn a_node_for_a_longer_repository_name_does_not_count() {
    let skift = Skift::serve().await;
    skift.add_titled("sb", &title("owner/sb-tools", 3), None, &LABELS);
    skift.add_titled("sb", &title("other/sb", 3), None, &LABELS);
    let tick = Tick::new(vec![(slug("owner/sb"), Ok(overdue_read(&[1])))]);
    assert_eq!(delivery_ids(&skip_filed(tick, &skift).await).len(), 1);
}

#[tokio::test]
async fn only_the_title_and_the_almanac_label_count() {
    let skift = Skift::serve().await;
    // Another node with the same title but no almanac label, and an almanac node whose body
    // quotes the title.
    skift.add_titled("sb", &title("owner/sb", 3), None, &["other"]);
    skift.add_titled(
        "sb",
        "tune the windows",
        Some(&format!("{}\n\nstill open", title("owner/sb", 3))),
        &LABELS,
    );
    let tick = Tick::new(vec![(slug("owner/sb"), Ok(overdue_read(&[1])))]);
    assert_eq!(delivery_ids(&skip_filed(tick, &skift).await).len(), 1);
}

#[tokio::test]
async fn a_project_skift_has_not_seen_files() {
    let skift = Skift::serve().await;
    skift.strict_projects();
    let tick = Tick::new(vec![(slug("owner/new"), Ok(overdue_read(&[1])))]);
    assert_eq!(delivery_ids(&skip_filed(tick, &skift).await).len(), 1);
}

#[tokio::test]
async fn nodes_beyond_the_first_page_are_read() {
    let skift = Skift::serve().await;
    for i in 0..105 {
        skift.add_titled("sb", &format!("chore {i}"), None, &LABELS);
    }
    skift.add_titled("sb", &title("owner/sb", 3), None, &LABELS);
    let tick = Tick::new(vec![(slug("owner/sb"), Ok(overdue_read(&[1])))]);
    assert!(delivery_ids(&skip_filed(tick, &skift).await).is_empty());
}

#[tokio::test]
async fn a_failed_read_files_nothing_for_that_repository_and_holds_coverage() {
    let skift = Skift::serve().await;
    skift.add_titled("sb", "unrelated", None, &LABELS);
    skift.break_project("sb");
    let tick = Tick::new(vec![
        (slug("owner/sb"), Ok(overdue_read(&[1]))),
        (slug("owner/quiet"), Ok(dependabot_off())),
    ]);
    let tick = skip_filed(tick, &skift).await;
    assert_eq!(tick.failed.len(), 1);
    assert!(tick.failed[0].0.contains("owner/sb"), "{:?}", tick.failed);
    assert!(delivery_ids(&tick).is_empty());
}

#[tokio::test]
async fn a_failed_read_does_not_hide_other_repositories() {
    let skift = Skift::serve().await;
    skift.add_titled("sb", "unrelated", None, &LABELS);
    skift.add_titled("other", "unrelated", None, &LABELS);
    skift.break_project("sb");
    let tick = Tick::new(vec![
        (slug("owner/sb"), Ok(overdue_read(&[1]))),
        (slug("owner/other"), Ok(overdue_read(&[1]))),
    ]);
    let ids = delivery_ids(&skip_filed(tick, &skift).await);
    assert_eq!(ids.len(), 1, "{ids:?}");
    assert!(ids[0].starts_with("scan:security-alerts/owner/other@"));
}

#[tokio::test]
async fn every_read_failing_fails_the_scan() {
    let skift = Skift::serve().await;
    skift.break_listing(true);
    let tick = Tick::new(vec![(slug("owner/sb"), Ok(overdue_read(&[1])))]);
    let tick = skip_filed(tick, &skift).await;
    assert!(tick.findings(TODAY).is_err());
}

#[tokio::test]
async fn an_open_coverage_node_holds_back_the_coverage_task() {
    let skift = Skift::serve().await;
    skift.add_titled(
        "brined-almanac",
        &coverage_title(13).to_string(),
        Some("old"),
        &LABELS,
    );
    let tick = Tick::new(vec![(slug("owner/sb"), Ok(dependabot_off()))]);
    assert!(delivery_ids(&skip_filed(tick, &skift).await).is_empty());

    skift.finish("brined-almanac#1", "done");
    let tick = Tick::new(vec![(slug("owner/sb"), Ok(dependabot_off()))]);
    let filed = delivery_ids(&skip_filed(tick, &skift).await);
    assert_eq!(filed.len(), 1);
    assert!(filed[0].starts_with("scan:security-alerts/coverage@"));
}

#[tokio::test]
async fn a_failed_coverage_read_holds_coverage_and_keeps_overdue() {
    let skift = Skift::serve().await;
    skift.add_titled("sb", "unrelated", None, &LABELS);
    skift.add_titled("brined-almanac", "unrelated", None, &LABELS);
    skift.break_project("brined-almanac");
    let tick = Tick::new(vec![
        (slug("owner/sb"), Ok(overdue_read(&[1]))),
        (slug("owner/quiet"), Ok(dependabot_off())),
    ]);
    let tick = skip_filed(tick, &skift).await;
    assert_eq!(tick.failed.len(), 1);
    assert!(tick.failed[0].0.contains("coverage"), "{:?}", tick.failed);
    let filed = delivery_ids(&tick);
    assert_eq!(filed.len(), 1, "{filed:?}");
    assert!(filed[0].starts_with("scan:security-alerts/owner/sb@"));
}

#[tokio::test]
async fn nothing_open_files_everything() {
    let skift = Skift::serve().await;
    skift.add_titled("sb", "unrelated", None, &LABELS);
    skift.add_titled("brined-almanac", "unrelated", None, &LABELS);
    let tick = Tick::new(vec![
        (slug("owner/sb"), Ok(overdue_read(&[1]))),
        (slug("owner/quiet"), Ok(dependabot_off())),
    ]);
    assert_eq!(delivery_ids(&skip_filed(tick, &skift).await).len(), 2);
}

#[test]
fn without_skift_every_finding_files() {
    let tick = Tick::new(vec![
        (slug("owner/sb"), Ok(overdue_read(&[1]))),
        (slug("owner/quiet"), Ok(dependabot_off())),
    ]);
    assert_eq!(delivery_ids(&tick).len(), 2);
}
