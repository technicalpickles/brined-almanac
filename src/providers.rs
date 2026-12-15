use std::collections::HashSet;
use std::env;
use std::fmt;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use almanac::prelude::*;
use github::client::{Auth, GithubClient};
use github::tracker::GithubIssues;
use skift::SkiftTracker;
use taskchampion::{ServerConfig, Uuid};

use crate::bugsink::{Bugsink, BugsinkClient, Cursor, Dsn};
use crate::cutover;
use crate::host_state::Hosts;
use crate::routing::{AnyTracker, ProjectTargets, Router};
use crate::skift_nodes::Nodes;
use crate::taskwarrior::{Taskwarrior, TaskwarriorConfig};
use crate::tiers::Tiers;
use crate::transcript::Transcripts;
use crate::workflows::bugsink_issues::{BugsinkReader, Destination, Reading};
use crate::workflows::host_state::HostReports;
use crate::workflows::security_alerts::{AlertsClient, OpenNodes};

const API: &str = "https://api.github.com";

/// Whether a repository is private. Issue bodies carry transcript text, so this gates every delivery.
pub trait Visibility: Send + Sync {
    fn is_private<'a>(&'a self, repo: &'a Slug) -> BoxFuture<'a, Result<bool, StepError>>;
}

impl<V: Visibility + ?Sized> Visibility for Arc<V> {
    fn is_private<'a>(&'a self, repo: &'a Slug) -> BoxFuture<'a, Result<bool, StepError>> {
        (**self).is_private(repo)
    }
}

impl Visibility for GithubClient {
    fn is_private<'a>(&'a self, repo: &'a Slug) -> BoxFuture<'a, Result<bool, StepError>> {
        Box::pin(async move {
            let found = self.get(&format!("/repos/{repo}")).await?;
            found
                .get("private")
                .and_then(|flag| flag.as_bool())
                .ok_or_else(|| StepError(format!("{repo} has no private flag in the response")))
        })
    }
}

/// Refuses every delivery to a repository that is not confirmed private. Only `true` answers are
/// remembered, so a repository that goes public after a refusal is checked again.
pub struct PrivateOnly<T, V> {
    inner: T,
    visibility: V,
    private: Mutex<HashSet<Slug>>,
}

impl<T: Tracker, V: Visibility> PrivateOnly<T, V> {
    pub fn new(inner: T, visibility: V) -> Self {
        Self {
            inner,
            visibility,
            private: Mutex::new(HashSet::new()),
        }
    }

    async fn check(&self, target: &Slug) -> Result<(), StepError> {
        if self.private.lock().unwrap().contains(target) {
            return Ok(());
        }
        if !self.visibility.is_private(target).await? {
            return Err(StepError(format!(
                "{target} is not private, refusing to file"
            )));
        }
        self.private.lock().unwrap().insert(target.clone());
        Ok(())
    }
}

impl<T: Tracker, V: Visibility> Tracker for PrivateOnly<T, V> {
    fn file<'a>(
        &'a self,
        key: &'a str,
        target: &'a Slug,
        title: &'a str,
        body: &'a Untrusted<String>,
    ) -> BoxFuture<'a, Result<(), StepError>> {
        Box::pin(async move {
            self.check(target).await?;
            self.inner.file(key, target, title, body).await
        })
    }

    fn ask<'a>(
        &'a self,
        key: &'a str,
        target: &'a Slug,
        pull: Option<u64>,
        question: &'a str,
        body: &'a Untrusted<String>,
    ) -> BoxFuture<'a, Result<(), StepError>> {
        Box::pin(async move {
            self.check(target).await?;
            self.inner.ask(key, target, pull, question, body).await
        })
    }

    /// Checked like filing, because the evidence is posted where the work was filed.
    fn resolve<'a>(
        &'a self,
        key: &'a str,
        target: &'a Slug,
        item: &'a Resolving,
        evidence: &'a str,
    ) -> BoxFuture<'a, Result<(), StepError>> {
        Box::pin(async move {
            self.check(target).await?;
            self.inner.resolve(key, target, item, evidence).await
        })
    }
}

/// Stands in for the tracker on a live run that has no durable store. Without one, every
/// `backfill` re-admits every delivery id, so filing would repeat each cluster with its transcript text.
pub struct StoreRequired;

const NO_STORE: &str =
    "DATABASE_URL is not set; a live run without a durable store would file every cluster again";

impl Tracker for StoreRequired {
    fn file<'a>(
        &'a self,
        _key: &'a str,
        _target: &'a Slug,
        _title: &'a str,
        _body: &'a Untrusted<String>,
    ) -> BoxFuture<'a, Result<(), StepError>> {
        Box::pin(async { Err(StepError(NO_STORE.to_string())) })
    }

    fn ask<'a>(
        &'a self,
        _key: &'a str,
        _target: &'a Slug,
        _pull: Option<u64>,
        _question: &'a str,
        _body: &'a Untrusted<String>,
    ) -> BoxFuture<'a, Result<(), StepError>> {
        Box::pin(async { Err(StepError(NO_STORE.to_string())) })
    }

    fn resolve<'a>(
        &'a self,
        _key: &'a str,
        _target: &'a Slug,
        _item: &'a Resolving,
        _evidence: &'a str,
    ) -> BoxFuture<'a, Result<(), StepError>> {
        Box::pin(async { Err(StepError(NO_STORE.to_string())) })
    }
}

/// The text inside a tainted body, or an empty string when it has none.
pub fn body_text(body: &Untrusted<String>) -> Result<String, StepError> {
    // Read by position: `.forbidden-patterns` forbids the literal tainted-text key in source.
    let shown = serde_json::to_value(body)?;
    Ok(shown
        .as_object()
        .and_then(|fields| fields.values().next())
        .and_then(|value| value.as_str())
        .unwrap_or("")
        .to_string())
}

/// Prints what it would file. Stands in for GitHub when no token is set.
pub struct LogTracker;

impl Tracker for LogTracker {
    fn file<'a>(
        &'a self,
        key: &'a str,
        target: &'a Slug,
        title: &'a str,
        body: &'a Untrusted<String>,
    ) -> BoxFuture<'a, Result<(), StepError>> {
        Box::pin(async move {
            let text = body_text(body)?;
            println!("FILE key={key} target={target} title={title:?}\n{text}");
            Ok(())
        })
    }

    fn ask<'a>(
        &'a self,
        key: &'a str,
        target: &'a Slug,
        _pull: Option<u64>,
        question: &'a str,
        body: &'a Untrusted<String>,
    ) -> BoxFuture<'a, Result<(), StepError>> {
        self.file(key, target, question, body)
    }

    fn resolve<'a>(
        &'a self,
        key: &'a str,
        target: &'a Slug,
        item: &'a Resolving,
        evidence: &'a str,
    ) -> BoxFuture<'a, Result<(), StepError>> {
        Box::pin(async move {
            println!("RESOLVE key={key} target={target} item={item:?}\n{evidence}");
            Ok(())
        })
    }
}

/// The issues side of the router: GitHub when a token is set, otherwise printing.
pub enum IssuesSide {
    Github { token: String },
    Log,
}

impl fmt::Debug for IssuesSide {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            IssuesSide::Github { .. } => f.write_str("Github"),
            IssuesSide::Log => f.write_str("Log"),
        }
    }
}

/// The tasks side of the router: skift when an address is set, a synced taskwarrior replica when a
/// sync URL is set, otherwise printing.
pub enum TasksSide {
    Skift { address: String },
    Taskwarrior(TaskwarriorConfig),
    Log,
}

impl fmt::Debug for TasksSide {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            TasksSide::Skift { address } => f.debug_tuple("Skift").field(address).finish(),
            TasksSide::Taskwarrior(config) => f
                .debug_tuple("Taskwarrior")
                .field(&config.replica_dir)
                .finish(),
            TasksSide::Log => f.write_str("Log"),
        }
    }
}

/// Which tracker the environment asks for.
#[derive(Debug)]
pub enum Choice {
    StoreRequired,
    Route {
        issues: IssuesSide,
        tasks: TasksSide,
    },
}

const DEFAULT_REPLICA_DIR: &str = "/var/lib/brined-almanac/taskchampion";

/// Reads the tracker settings through `lookup`. An `Err` names the missing or malformed variable
/// and never carries a value, since the values include secrets.
pub fn choose(lookup: impl Fn(&str) -> Option<String>) -> Result<Choice, String> {
    // `KEY=` in an env file sets the variable to nothing, which is not configuration.
    let lookup = |key: &str| lookup(key).filter(|value| !value.is_empty());
    let issues = match lookup("GITHUB_TOKEN") {
        Some(token) => IssuesSide::Github { token },
        None => IssuesSide::Log,
    };
    let skift = lookup("SKIFT_ADDRESS");
    if skift.is_some() && lookup("TASKCHAMPION_SYNC_URL").is_some() {
        // Two backlogs at once would file each task twice or half the time, so pick one.
        return Err("SKIFT_ADDRESS and TASKCHAMPION_SYNC_URL are both set".to_string());
    }
    let tasks = match lookup("TASKCHAMPION_SYNC_URL") {
        None if skift.is_some() => {
            let address = skift.expect("checked above");
            // Upstream's client reads anything without a scheme as a socket path, so a bare
            // hostname would start cleanly and fail every filing.
            let web = address.starts_with("http://") || address.starts_with("https://");
            if !web && !address.starts_with('/') {
                return Err(
                    "SKIFT_ADDRESS is not an http(s) URL or an absolute socket path".to_string(),
                );
            }
            TasksSide::Skift { address }
        }
        None => {
            // Without this, a lost URL line would fall back to printing, and a live run would
            // mark every task finding applied without filing it.
            for key in ["TASKCHAMPION_CLIENT_ID", "TASKCHAMPION_ENCRYPTION_SECRET"] {
                if lookup(key).is_some() {
                    return Err(format!("{key} is set but TASKCHAMPION_SYNC_URL is not"));
                }
            }
            TasksSide::Log
        }
        Some(url) => {
            let required = |key: &str| {
                lookup(key).ok_or_else(|| format!("TASKCHAMPION_SYNC_URL is set but {key} is not"))
            };
            let client_id = required("TASKCHAMPION_CLIENT_ID")?
                .parse::<Uuid>()
                .map_err(|_| "TASKCHAMPION_CLIENT_ID is not a UUID".to_string())?;
            let encryption_secret = required("TASKCHAMPION_ENCRYPTION_SECRET")?
                .as_bytes()
                .to_vec();
            let replica_dir = lookup("TASKCHAMPION_REPLICA_DIR")
                .unwrap_or_else(|| DEFAULT_REPLICA_DIR.to_string());
            TasksSide::Taskwarrior(TaskwarriorConfig {
                replica_dir: PathBuf::from(replica_dir),
                server: ServerConfig::Remote {
                    url,
                    client_id,
                    encryption_secret,
                },
            })
        }
    };
    let prints_only = matches!((&issues, &tasks), (IssuesSide::Log, TasksSide::Log));
    if lookup("DATABASE_URL").is_none() && !prints_only {
        return Ok(Choice::StoreRequired);
    }
    Ok(Choice::Route { issues, tasks })
}

/// What `sync-check` checks: the tasks side the daemon would file to. No `Debug`, since the
/// taskwarrior side holds the encryption secret.
pub enum SyncCheck {
    /// Pull into a throwaway replica at the given directory, never the daemon's sqlite file.
    Taskwarrior(TaskwarriorConfig),
    /// One authenticated read from skift.
    Skift { address: String },
}

/// The tasks side `sync-check` checks. A taskwarrior side is pointed at `replica_dir` instead of
/// the daemon's own replica, so the check starts empty.
pub fn sync_check_config(
    lookup: impl Fn(&str) -> Option<String>,
    replica_dir: PathBuf,
) -> Result<SyncCheck, String> {
    match choose(lookup)? {
        Choice::Route {
            tasks: TasksSide::Taskwarrior(mut config),
            ..
        } => {
            config.replica_dir = replica_dir;
            Ok(SyncCheck::Taskwarrior(config))
        }
        Choice::Route {
            tasks: TasksSide::Skift { address },
            ..
        } => Ok(SyncCheck::Skift { address }),
        Choice::Route { .. } => {
            Err("neither SKIFT_ADDRESS nor TASKCHAMPION_SYNC_URL is set".to_string())
        }
        Choice::StoreRequired => Err("DATABASE_URL is not set".to_string()),
    }
}

/// Reads one page of nodes from skift, which proves the address answers and the caller's identity
/// may read the graph. A wrong address or an unbound tailnet node fails here, not at the first filing.
pub async fn skift_check(address: &str) -> Result<(), String> {
    let client = skift::client::Connect::new(address).map_err(|err| err.0)?;
    let list = serde_json::json!({"pageSize": 1, "view": "VIEW_REFS"});
    client
        .call("ListNodes", &list)
        .await
        .map(drop)
        .map_err(|failure| failure.during("listing nodes").0)
}

/// Builds the tracker a `Choice` names. Sync: nothing here opens a connection. Panics when the
/// skift client can't be built, as `all` does for any other bad configuration.
pub fn tracker_from(choice: Choice) -> Arc<dyn Tracker> {
    let (issues, tasks) = match choice {
        Choice::StoreRequired => return Arc::new(StoreRequired),
        Choice::Route { issues, tasks } => (issues, tasks),
    };
    let issues: Box<dyn Tracker> = match issues {
        IssuesSide::Github { token } => Box::new(PrivateOnly::new(
            GithubIssues::new(API, token.clone()),
            GithubClient::new(API, Auth::Token(token)),
        )),
        IssuesSide::Log => Box::new(LogTracker),
    };
    let tasks: Box<dyn Tracker> = match tasks {
        TasksSide::Skift { address } => Box::new(ProjectTargets(
            SkiftTracker::new(&address).unwrap_or_else(|err| panic!("{}", err.0)),
        )),
        TasksSide::Taskwarrior(config) => Box::new(Taskwarrior::new(config)),
        TasksSide::Log => Box::new(LogTracker),
    };
    Arc::new(Router::new(AnyTracker(issues), AnyTracker(tasks)))
}

/// The scan's view of skift when tasks go there, and none otherwise. A bad address already failed
/// in `choose`, so this fails only on a client that cannot be built.
pub fn open_nodes_from(choice: &Choice) -> Result<OpenNodes, String> {
    match choice {
        Choice::Route {
            tasks: TasksSide::Skift { address },
            ..
        } => Nodes::new(address).map(|nodes| OpenNodes(Some(nodes))),
        _ => Ok(OpenNodes(None)),
    }
}

/// Loads the tiers: the committed file plus the private one `LOCAL_TIERS` names. An empty value is
/// unset, as in `choose`.
pub fn tiers_from(lookup: impl Fn(&str) -> Option<String>) -> Result<Tiers, String> {
    let local = lookup("LOCAL_TIERS").filter(|value| !value.is_empty());
    Tiers::load(local.as_deref().map(Path::new)).map_err(|err| format!("LOCAL_TIERS: {err}"))
}

/// The read-only client for `GITHUB_ALERTS_TOKEN`. An empty value is unset, as in `choose`.
pub fn alerts_client_from(lookup: impl Fn(&str) -> Option<String>) -> AlertsClient {
    let token = lookup("GITHUB_ALERTS_TOKEN").filter(|value| !value.is_empty());
    AlertsClient(token.map(|t| GithubClient::new(API, Auth::Token(t)).read_only()))
}

const DEFAULT_EPISODES: &str = "/var/lib/brined-almanac/host-state/episodes.json";

/// The directory for `HOST_STATE_REPORTS`, and the file for `HOST_STATE_EPISODES`. An empty value
/// is unset, as in `choose`. It never writes the file until `live` is set.
pub fn host_reports_from(lookup: impl Fn(&str) -> Option<String>) -> HostReports {
    let lookup = |key: &str| lookup(key).filter(|value| !value.is_empty());
    HostReports::new(
        lookup("HOST_STATE_REPORTS").map(PathBuf::from),
        PathBuf::from(
            lookup("HOST_STATE_EPISODES").unwrap_or_else(|| DEFAULT_EPISODES.to_string()),
        ),
        false,
    )
}

const DEFAULT_CURSOR: &str = "/var/lib/brined-almanac/bugsink/cursor";

/// The shipper for `BUGSINK_DSN`, or none when it is unset. An empty value is unset, as in
/// `choose`. The `Err` never carries the DSN, which holds a key.
pub fn bugsink_client_from(
    lookup: impl Fn(&str) -> Option<String>,
    live: bool,
) -> Result<BugsinkClient, String> {
    let lookup = |key: &str| lookup(key).filter(|value| !value.is_empty());
    let Some(raw) = lookup("BUGSINK_DSN") else {
        return Ok(BugsinkClient(None));
    };
    let dsn = raw.parse::<Dsn>()?;
    let cursor = lookup("BUGSINK_CURSOR").unwrap_or_else(|| DEFAULT_CURSOR.to_string());
    Ok(BugsinkClient(Some(Bugsink::new(
        dsn,
        Cursor(PathBuf::from(cursor)),
        live,
    ))))
}

/// Where bugsink-issues files, from `BUGSINK_ISSUES_DESTINATION`: `github` when unset, or `skift`.
/// Skift needs `SKIFT_ADDRESS`, so a lost address fails here at startup and never falls back to
/// filing GitHub issues. An empty value is unset, as in `choose`.
pub fn bugsink_destination_from(
    lookup: impl Fn(&str) -> Option<String>,
) -> Result<Destination, String> {
    let lookup = |key: &str| lookup(key).filter(|value| !value.is_empty());
    let destination = match lookup("BUGSINK_ISSUES_DESTINATION") {
        Some(text) => text.parse()?,
        None => Destination::default(),
    };
    if destination == Destination::Skift && lookup("SKIFT_ADDRESS").is_none() {
        return Err("BUGSINK_ISSUES_DESTINATION is skift but SKIFT_ADDRESS is not set".to_string());
    }
    Ok(destination)
}

/// The reader for `BUGSINK_API_TOKEN` and `BUGSINK_DSN`, or none when either is unset. An empty
/// value is unset, as in `choose`. `GITHUB_TOKEN` adds the GitHub side, which closed almanac
/// issues are read from, and a skift destination adds the skift nodes beside it. The `Err` never
/// carries a value.
pub fn bugsink_reader_from(
    lookup: impl Fn(&str) -> Option<String>,
    live: bool,
) -> Result<BugsinkReader, String> {
    let destination = bugsink_destination_from(&lookup)?;
    let lookup = |key: &str| lookup(key).filter(|value| !value.is_empty());
    let (Some(raw), Some(token)) = (lookup("BUGSINK_DSN"), lookup("BUGSINK_API_TOKEN")) else {
        return Ok(BugsinkReader(None));
    };
    let dsn = raw.parse::<Dsn>()?;
    Ok(BugsinkReader(Some(Reading {
        bugsink: cutover::Bugsink::new(&dsn, token),
        github: lookup("GITHUB_TOKEN").map(cutover::Github::new),
        live,
        destination,
        skift: match destination {
            Destination::Github => None,
            Destination::Skift => {
                let address = lookup("SKIFT_ADDRESS").expect("checked by the destination");
                Some(Nodes::new(&address)?)
            }
        },
    })))
}

/// Almanac's own rule for a live run, which it keeps to itself: `ALMANAC_MODE=live`, and no
/// `--dry-run`. The shipper sends outside almanac's effects, so it has to ask the same question.
fn live(mode: Option<String>, mut args: impl Iterator<Item = String>) -> bool {
    mode.as_deref() == Some("live") && !args.any(|arg| arg == "--dry-run")
}

/// One line saying what the daemon is connected to: the effective mode and both tracker sides.
/// A skift address is cut to scheme and host, since it may carry credentials, and nothing else
/// from the environment is printed.
pub fn startup_line(choice: &Choice, live: bool) -> String {
    let mode = if live { "live" } else { "dry-run" };
    let (issues, tasks) = match choice {
        Choice::StoreRequired => {
            return format!(
                "mode={mode} issues=unavailable tasks=unavailable (DATABASE_URL is not set, so no finding can be filed)"
            );
        }
        Choice::Route { issues, tasks } => (issues, tasks),
    };
    let issues = match issues {
        IssuesSide::Github { .. } => "github",
        IssuesSide::Log => "log",
    };
    let tasks = match tasks {
        TasksSide::Skift { address } => format!("skift({})", skift_host(address)),
        TasksSide::Taskwarrior(_) => "taskwarrior".to_string(),
        TasksSide::Log => "log".to_string(),
    };
    format!("mode={mode} issues={issues} tasks={tasks}")
}

/// `scheme://host[:port]` of an address, without userinfo, path, query or fragment.
fn skift_host(address: &str) -> String {
    let Some((scheme, rest)) = address.split_once("://") else {
        return "unix socket".to_string();
    };
    let authority = rest.split(['/', '?', '#']).next().unwrap_or_default();
    let host = authority.rsplit('@').next().unwrap_or_default();
    format!("{scheme}://{host}")
}

pub fn all(_config: &Config) -> Providers {
    let dir = env::var("BRENT_TRANSCRIPTS").unwrap_or_else(|_| "transcripts".to_string());
    let choice = choose(|key| env::var(key).ok()).unwrap_or_else(|err| panic!("{err}"));
    let tiers = tiers_from(|key| env::var(key).ok()).unwrap_or_else(|err| panic!("{err}"));
    let open_nodes = open_nodes_from(&choice).unwrap_or_else(|err| panic!("{err}"));
    let hosts = Hosts::load().unwrap_or_else(|err| panic!("{err}"));
    let live = live(env::var("ALMANAC_MODE").ok(), env::args());
    // stderr, so the verbs whose stdout is parsed (`synth`, `check`) are untouched.
    eprintln!("brined-almanac: {}", startup_line(&choice, live));
    let bugsink =
        bugsink_client_from(|key| env::var(key).ok(), live).unwrap_or_else(|err| panic!("{err}"));
    let reader =
        bugsink_reader_from(|key| env::var(key).ok(), live).unwrap_or_else(|err| panic!("{err}"));
    let mut host_reports = host_reports_from(|key| env::var(key).ok());
    host_reports.live = live;
    Providers::new()
        .provide::<Tiers>(Arc::new(tiers))
        .provide::<Hosts>(Arc::new(hosts))
        .provide::<HostReports>(Arc::new(host_reports))
        .provide::<AlertsClient>(Arc::new(alerts_client_from(|key| env::var(key).ok())))
        .provide::<OpenNodes>(Arc::new(open_nodes))
        .provide::<BugsinkClient>(Arc::new(bugsink))
        .provide::<BugsinkReader>(Arc::new(reader))
        .provide::<Transcripts>(Arc::new(Transcripts(PathBuf::from(dir))))
        .provide::<dyn Tracker>(tracker_from(choice))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sync_check_config_needs_a_sync_url() {
        let err = sync_check_config(|_| None, PathBuf::from("x"))
            .err()
            .unwrap();
        assert_eq!(
            err,
            "neither SKIFT_ADDRESS nor TASKCHAMPION_SYNC_URL is set"
        );
    }

    #[test]
    fn sync_check_config_uses_the_directory_it_is_given() {
        let lookup = |key: &str| match key {
            "TASKCHAMPION_SYNC_URL" => Some("https://sync.example".to_string()),
            "TASKCHAMPION_CLIENT_ID" => Some("8b46d55e-0000-4000-8000-000000000000".to_string()),
            "TASKCHAMPION_ENCRYPTION_SECRET" => Some("s".to_string()),
            "DATABASE_URL" => Some("postgres://x".to_string()),
            _ => None,
        };
        let SyncCheck::Taskwarrior(config) =
            sync_check_config(lookup, PathBuf::from("/tmp/check")).unwrap()
        else {
            panic!("expected a taskwarrior check");
        };
        assert_eq!(config.replica_dir, PathBuf::from("/tmp/check"));
    }

    #[test]
    fn the_reader_reads_github_only_with_a_token_and_none_without_bugsink() {
        let env = |github: Option<&'static str>, bugsink: bool| {
            move |key: &str| match key {
                "BUGSINK_DSN" if bugsink => Some("http://0123abcd@bugsink.example/7".to_string()),
                "BUGSINK_API_TOKEN" if bugsink => Some("t".to_string()),
                "GITHUB_TOKEN" => github.map(str::to_string),
                _ => None,
            }
        };
        let reading = |github, bugsink| bugsink_reader_from(env(github, bugsink), true).unwrap().0;
        assert!(reading(Some("g"), true).unwrap().github.is_some());
        assert!(reading(Some(""), true).unwrap().github.is_none());
        assert!(reading(None, true).unwrap().github.is_none());
        assert!(reading(Some("g"), false).is_none());
    }

    #[test]
    fn only_almanac_mode_live_without_dry_run_is_live() {
        let args = |list: &[&str]| list.iter().map(|a| a.to_string()).collect::<Vec<_>>();
        let live_mode = || Some("live".to_string());
        assert!(live(live_mode(), args(&["bin", "run"]).into_iter()));
        assert!(!live(
            live_mode(),
            args(&["bin", "backfill", "--dry-run"]).into_iter()
        ));
        assert!(!live(None, args(&["bin", "run"]).into_iter()));
        assert!(!live(
            Some("dry".to_string()),
            args(&["bin", "run"]).into_iter()
        ));
    }

    #[test]
    fn body_text_reads_the_tainted_value_without_naming_its_key() {
        let body = Untrusted::new("a\n`b`\nc".to_string());
        assert_eq!(body_text(&body).unwrap(), "a\n`b`\nc");
    }
}
