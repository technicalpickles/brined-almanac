//! What the Go port's `compare` needs from the Rust side that `simulate` cannot show: the run key
//! an event gets, and what a workflow's scans find at a fixed time from recorded inputs.
//!
//! `compare-probe key KIND FILE` prints `<workflow>=<key>`, one line for each workflow that would
//! run the event. `compare-probe scan WORKFLOW FILE` runs the scans in FILE in turn against one
//! runtime, live, with an in-memory store and the `LogTracker`. For each scan it prints what the
//! `LogTracker` prints, then a line `SCAN {...}`. `compare/scan.go` reads both and says what FILE
//! holds.

use std::path::Path;
use std::sync::{Arc, Mutex};

use almanac::prelude::*;
use almanac::providers::Requirement;
use almanac::runtime::{Backfill, Outcome, Runtime};
use almanac::workflow::{Decided, Found, Identity};
use brined_almanac::bugsink::{BugsinkClient, Dsn};
use brined_almanac::cutover::Bugsink;
use brined_almanac::host_state::Hosts;
use brined_almanac::providers::LogTracker;
use brined_almanac::skift_nodes::Nodes;
use brined_almanac::transcript::Transcripts;
use brined_almanac::workflows;
use brined_almanac::workflows::bugsink_issues::{BugsinkReader, Destination, Reading};
use brined_almanac::workflows::host_state::HostReports;
use brined_almanac::workflows::security_alerts::{Tick, read_repo};
use github::client::{Auth, GithubClient};
use serde::Deserialize;
use serde_json::{Map, Value, json};
use time::OffsetDateTime;
use time::format_description::well_known::Rfc3339;

#[allow(dead_code)]
#[path = "../tests/support/api.rs"]
mod api;
#[allow(dead_code)]
#[path = "../tests/support/skift.rs"]
mod skift;

use api::Api;
use skift::Skift;

/// What a link to the fake Bugsink is written as, since its port changes on every run.
const BUGSINK: &str = "http://bugsink.example";

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Recorded {
    /// What the case shows, for a reader.
    #[allow(dead_code)]
    about: String,
    /// host-state's `hosts.toml`.
    #[serde(default)]
    hosts: String,
    /// The repositories security-alerts watches.
    #[serde(default)]
    repositories: Vec<String>,
    scans: Vec<Scan>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Scan {
    /// RFC 3339. bugsink-issues never reads the clock.
    now: Option<String>,
    /// host-state's report files, by host.
    #[serde(default)]
    reports: Map<String, Value>,
    /// What Bugsink or GitHub answers, by request target. Any other target is a 404.
    #[serde(default)]
    answers: Map<String, Value>,
    /// The titles of the nodes open in each skift project. With none given, tasks do not go to
    /// skift, so security-alerts does not ask it.
    open: Option<Map<String, Value>>,
    /// The skift projects that are archived.
    #[serde(default)]
    archived: Vec<String>,
}

impl Scan {
    fn now(&self) -> OffsetDateTime {
        let now = self.now.as_deref().expect("this scan needs a now");
        OffsetDateTime::parse(now, &Rfc3339).expect("now is RFC 3339")
    }

    async fn api(&self) -> Api {
        let answers = self.answers.iter();
        Api::serve(answers.map(|(t, a)| (t.as_str(), a.clone())).collect()).await
    }
}

type Finds = Result<Vec<(String, Value)>, StepError>;

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    match args[..] {
        ["key", kind, file] => {
            let payload = serde_json::from_str(&read(file)).expect("the event is JSON");
            for (workflow, key) in keys(&workflows::all(), kind, &payload) {
                println!("{workflow}={key}");
            }
        }
        ["scan", workflow, file] => {
            let recorded = serde_json::from_str(&read(file)).expect("the case is scans");
            scan(workflow, recorded).await;
        }
        _ => {
            eprintln!("usage: compare-probe key KIND FILE | compare-probe scan WORKFLOW FILE");
            std::process::exit(2);
        }
    }
}

fn read(file: &str) -> String {
    std::fs::read_to_string(file).unwrap_or_else(|e| panic!("{file}: {e}"))
}

/// The run key of the event in each workflow that would run it.
fn keys(
    workflows: &[Box<dyn Registered>],
    kind: &str,
    payload: &Value,
) -> Vec<(&'static str, String)> {
    let handling = workflows.iter().filter(|w| w.handles(kind));
    handling
        .filter_map(|w| Some((w.name(), w.identify(payload).ok()?)))
        .filter(|(_, identity)| identity.wanted)
        .map(|(name, identity)| (name, identity.key))
        .collect()
}

async fn scan(workflow: &str, recorded: Recorded) {
    let (scripted, script) = Scripted::of(workflow);
    let kind = scripted.kind();
    let rt = Runtime::new(
        vec![Box::new(scripted)],
        Providers::new()
            // Filing asks it only where a filing goes, which is GitHub without one.
            .provide::<BugsinkReader>(Arc::new(BugsinkReader(None)))
            .provide::<dyn Tracker>(Arc::new(LogTracker)),
    )
    .in_mode(Mode::Live);
    let dir = tempfile::tempdir().unwrap();
    let reports = HostReports::new(
        Some(dir.path().join("reports")),
        dir.path().join("episodes.json"),
        true,
    );
    for scan in &recorded.scans {
        let finds = match workflow {
            "host-state" => host_state(&reports, &recorded, scan),
            "security-alerts" => security_alerts(&recorded, scan).await,
            "bugsink-issues" => bugsink_issues(dir.path(), scan).await,
            other => panic!("no scan of {other} here"),
        };
        report(&rt, &script, kind, finds).await;
    }
}

/// Backfills with what a scan found, settles it, and prints the scan.
async fn report(rt: &Runtime, script: &Script, kind: &'static str, finds: Finds) {
    let (finds, error) = match finds {
        Ok(finds) => (finds, None),
        Err(StepError(why)) => (vec![], Some(why)),
    };
    let mut found = vec![];
    for (delivery_id, payload) in &finds {
        let key: Vec<_> = keys(&workflows::all(), kind, payload)
            .iter()
            .map(|(workflow, key)| format!("{workflow}={key}"))
            .collect();
        found.push(json!({
            "delivery_id": delivery_id,
            "kind": kind,
            "payload": payload,
            "key": key.join("\n"),
        }));
    }
    let finds = finds.into_iter().map(|(delivery_id, payload)| Found {
        delivery_id,
        kind,
        payload,
    });
    script.lock().unwrap().finds = Some(finds.collect());
    let Backfill {
        queued,
        unchanged,
        rejected,
        ..
    } = rt.backfill(None).await.unwrap();
    let mut outcomes = vec![];
    for outcome in rt.settle().await.unwrap() {
        // As the binary's `simulate` prints an outcome.
        outcomes.push(match &outcome {
            Outcome::Ran { run_id, .. } => {
                let effects = rt.effects_of(run_id).await.unwrap();
                let statuses: Vec<_> = effects.iter().map(|e| e.status).collect();
                format!("{outcome:?} recorded as {statuses:?}")
            }
            other => format!("{other:?}"),
        });
    }
    let line = json!({
        "error": error,
        "found": found,
        "queued": queued,
        "unchanged": unchanged,
        "rejected": rejected,
        "outcomes": outcomes,
    });
    println!("SCAN {line}");
}

fn host_state(reports: &HostReports, recorded: &Recorded, scan: &Scan) -> Finds {
    let dir = reports.dir.as_ref().unwrap();
    std::fs::create_dir_all(dir).unwrap();
    for (host, report) in &scan.reports {
        std::fs::write(dir.join(format!("{host}.json")), report.to_string()).unwrap();
    }
    let hosts = Hosts::parse(&recorded.hosts).expect("hosts");
    Ok(reports.scan(&hosts, scan.now()))
}

/// security-alerts' own scan reads the clock, so this makes the calls it makes, at `now`.
async fn security_alerts(recorded: &Recorded, scan: &Scan) -> Finds {
    let api = scan.api().await;
    let client = GithubClient::new(api.origin.clone(), Auth::Token("token".into()));
    let mut results = vec![];
    for repo in &recorded.repositories {
        let repo: Slug = repo.parse().expect("a repository");
        let read = read_repo(&client, &repo).await;
        results.push((repo, read));
    }
    let mut tick = Tick::new(results);
    let today = scan.now().date();
    if let Some(open) = &scan.open {
        let skift = Skift::serve().await;
        for (project, titles) in open {
            for title in titles.as_array().expect("titles") {
                let title = title.as_str().expect("a title");
                skift.add_titled(project, title, None, &["almanac"]);
            }
        }
        for project in &scan.archived {
            skift.archive(project);
        }
        let nodes = Nodes::new(&skift.address).unwrap();
        tick.skip_filed(&nodes, today).await;
    }
    tick.findings(today)
}

async fn bugsink_issues(empty: &Path, scan: &Scan) -> Finds {
    let api = scan.api().await;
    let dsn: Dsn = format!("http://0123abcd@{}/7", api.origin.replace("http://", ""))
        .parse()
        .unwrap();
    let reader = BugsinkReader(Some(Reading {
        bugsink: Bugsink::new(&dsn, "token".into()),
        github: None,
        live: true,
        destination: Destination::Github,
        skift: None,
    }));
    let transcripts = empty.join("transcripts");
    std::fs::create_dir_all(&transcripts).unwrap();
    let providers = Providers::new()
        .provide::<BugsinkClient>(Arc::new(BugsinkClient(None)))
        .provide::<BugsinkReader>(Arc::new(reader))
        .provide::<Transcripts>(Arc::new(Transcripts(transcripts)));
    let (scripted, script) = Scripted::of("bugsink-issues");
    Runtime::new(vec![Box::new(scripted)], providers)
        .backfill(None)
        .await
        .map_err(|e| StepError(e.to_string().replace(&api.origin, BUGSINK)))?;
    let found = std::mem::take(&mut script.lock().unwrap().kept);
    Ok(found
        .into_iter()
        .map(|f| {
            let payload = f.payload.to_string().replace(&api.origin, BUGSINK);
            (f.delivery_id, serde_json::from_str(&payload).unwrap())
        })
        .collect())
}

/// What a `Scripted` scan answers, and what the workflow's own scan found.
#[derive(Default)]
struct Finding {
    finds: Option<Vec<Found>>,
    kept: Vec<Found>,
}

type Script = Arc<Mutex<Finding>>;

/// A workflow whose scan answers with the script's finds. With none, it runs its own scan, keeps
/// what that found in the script, and hands the runtime nothing: only the runtime can make a
/// `Scanner`, so this is how to see a scan's findings before they are ingested.
struct Scripted {
    inner: Box<dyn Registered>,
    script: Script,
}

impl Scripted {
    fn of(workflow: &str) -> (Scripted, Script) {
        let script = Script::default();
        let inner = workflows::all()
            .into_iter()
            .find(|w| w.name() == workflow)
            .unwrap_or_else(|| panic!("no workflow {workflow}"));
        let scripted = Scripted {
            inner,
            script: script.clone(),
        };
        (scripted, script)
    }
}

impl Registered for Scripted {
    fn name(&self) -> &'static str {
        self.inner.name()
    }
    fn intent(&self) -> &'static str {
        self.inner.intent()
    }
    fn kind(&self) -> &'static str {
        self.inner.kind()
    }
    fn handles(&self, kind: &str) -> bool {
        self.inner.handles(kind)
    }
    fn runs_per_hour(&self) -> u32 {
        self.inner.runs_per_hour()
    }
    fn may(&self) -> &'static [EffectKind] {
        self.inner.may()
    }
    fn agent_names(&self) -> Vec<&'static str> {
        self.inner.agent_names()
    }
    fn requirements(&self) -> Vec<Requirement> {
        self.inner.requirements()
    }
    fn identify(&self, payload: &Value) -> Result<Identity, Malformed> {
        self.inner.identify(payload)
    }
    fn execute<'a>(
        &'a self,
        cx: &'a Cx,
        payload: &'a Value,
    ) -> BoxFuture<'a, Result<Decided, Halt>> {
        self.inner.execute(cx, payload)
    }
    fn scan<'a>(&'a self, scanner: &'a Scanner) -> BoxFuture<'a, Result<Vec<Found>, StepError>> {
        Box::pin(async move {
            let scripted = self.script.lock().unwrap().finds.take();
            if let Some(finds) = scripted {
                return Ok(finds);
            }
            let kept = self.inner.scan(scanner).await?;
            self.script.lock().unwrap().kept = kept;
            Ok(vec![])
        })
    }
    fn manifest(&self) -> Value {
        self.inner.manifest()
    }
}
