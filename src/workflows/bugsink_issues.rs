use std::collections::BTreeSet;

use almanac::prelude::*;
use serde::{Deserialize, Serialize};
use serde_json::json;

use crate::bugsink::ship_from;
use crate::bugsink_api::{Issue, Labels, generation, labels, last_unmuted, seen};
use crate::classes::{class_named, owner_of, task_target_of};
use crate::cutover::{self, Linked, PROJECTS, REPOS};
use crate::resolve_on_close::{
    MUTE_WAKE_EVENTS, Open, Verdict, decide, mute_comment, resolve_comment,
};
use crate::skift_nodes::Nodes;
use crate::transcript::{Transcripts, read};

/// Where bugsink-issues files its reports, and so which items resolve-on-close reads. GitHub is
/// the default because the worker that works these reports still lists GitHub issues.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Destination {
    #[default]
    Github,
    Skift,
}

impl std::str::FromStr for Destination {
    type Err = String;

    fn from_str(text: &str) -> Result<Self, String> {
        match text {
            "github" => Ok(Destination::Github),
            "skift" => Ok(Destination::Skift),
            _ => Err("BUGSINK_ISSUES_DESTINATION is not github or skift".to_string()),
        }
    }
}

/// Always provided, because almanac checks a scan's providers at startup. `None` means no API
/// token or no DSN.
pub struct BugsinkReader(pub Option<Reading>);

pub struct Reading {
    pub bugsink: cutover::Bugsink,
    /// `None` without `GITHUB_TOKEN`, which turns off acting on closed almanac issues.
    pub github: Option<cutover::Github>,
    /// A dry run reads and says what it would do, and changes nothing in Bugsink.
    pub live: bool,
    pub destination: Destination,
    /// The skift nodes to read beside GitHub's issues. Set exactly when `destination` is skift.
    pub skift: Option<Nodes>,
}

clean! {
    pub struct Surface {
        pub name: Slug,
        pub count: u64,
    }
}

observed! {
    /// A Bugsink issue that should have a GitHub issue. `generation` counts the times it came
    /// back after being resolved. `reason` is transcript text, so it is tainted.
    pub struct Unaddressed {
        pub issue: Slug,
        pub generation: u64,
        pub service: Slug,
        pub tool: Slug,
        pub class: Slug,
        pub count: u64,
        pub first_seen: Slug,
        pub last_seen: Slug,
        pub ingest_dated: bool,
        pub surfaces: Vec<Surface>,
        pub sessions: u64,
        pub link: Slug,
        pub reason: Untrusted<String>,
    }
}

impl Event for Unaddressed {
    const KIND: &'static str = "bugsink.issue.unaddressed";
    fn parse(p: &Payload<'_>) -> Result<Self, Malformed> {
        Ok(Self {
            issue: p.field("/issue")?,
            generation: p.field("/generation")?,
            service: p.field("/service")?,
            tool: p.field("/tool")?,
            class: p.field("/class")?,
            count: p.field("/count")?,
            first_seen: p.field("/first_seen")?,
            last_seen: p.field("/last_seen")?,
            ingest_dated: p.field("/ingest_dated")?,
            surfaces: p.field("/surfaces")?,
            sessions: p.field("/sessions")?,
            link: p.field("/link")?,
            reason: p.text("/reason")?,
        })
    }
}

/// An issue wants a GitHub issue when nobody has resolved or muted it and it has as many events
/// as its class needs. A class with no threshold never files.
pub fn unaddressed(issue: &Issue, class: &str) -> bool {
    !issue.resolved
        && !issue.muted
        && class_named(class)
            .threshold
            .is_some_and(|needed| issue.count >= needed)
}

/// The delivery id of a Bugsink issue's generation, which the runtime admits once per store.
/// GitHub's is what it has always been, so a deploy with the default admits nothing again. Skift's
/// is its own: the store already holds every open report's GitHub id, and sharing it would make
/// the first scan after the switch drop the report as a duplicate and file no node.
pub fn delivery_id(issue: &str, generation: u64, destination: Destination) -> String {
    match destination {
        Destination::Github => format!("bugsink:{issue}~{generation}"),
        Destination::Skift => format!("bugsink:{issue}:skift~{generation}"),
    }
}

fn scanned(
    issue: &Issue,
    labels: &Labels,
    generation: u64,
    (first_seen, last_seen, ingest_dated): (String, String, bool),
    link: String,
    destination: Destination,
) -> Scanned<Unaddressed> {
    let surfaces: Vec<_> = labels
        .surfaces
        .iter()
        .map(|(name, count)| json!({"name": name, "count": count}))
        .collect();
    let payload = json!({
        "issue": issue.id,
        "generation": generation,
        "service": labels.service,
        "tool": labels.tool,
        "class": labels.class,
        "count": issue.count,
        "first_seen": first_seen,
        "last_seen": last_seen,
        "ingest_dated": ingest_dated,
        "surfaces": surfaces,
        "sessions": labels.sessions,
        "link": link,
        "reason": issue.reason,
    });
    Scanned::new(delivery_id(&issue.id, generation, destination), payload)
}

/// Every almanac item that links a Bugsink issue, from every source `reading` is set to read.
/// All or nothing: an error from any source is returned, never skipped, because the items left
/// out of a partial read could be the newer ones, and `decide` would act on an older close.
/// `Ok(None)` is a source that is not configured and has to be.
async fn linked_items(reading: &Reading) -> Result<Option<Vec<Linked>>, String> {
    let mut linked = vec![];
    match (&reading.github, reading.destination) {
        (Some(github), _) => {
            for repo in REPOS {
                linked.extend(github.linked(repo).await?);
            }
        }
        (None, Destination::Github) => {
            eprintln!("bugsink-issues: GITHUB_TOKEN is not set, not resolving closed issues");
            return Ok(None);
        }
        // Without a token the old issues are unread, which can only leave a Bugsink issue alone:
        // every node is newer than every GitHub issue it could be mistaken for.
        (None, Destination::Skift) => {}
    }
    if let Some(nodes) = &reading.skift {
        for project in PROJECTS {
            linked.extend(nodes.linked(project).await?);
        }
    }
    Ok(Some(linked))
}

/// Resolves or mutes each open Bugsink issue whose almanac issue was closed, or whose skift node
/// was completed or dropped, so that the close never hides the failure's next event. Returns the
/// issues it settled, which the scan must not report again. Every failure is printed and skipped:
/// GitHub, skift or Bugsink being down must not stop the filing that follows.
async fn settle_closed(reading: &Reading, open: &[Issue]) -> BTreeSet<String> {
    let mut settled = BTreeSet::new();
    let linked = match linked_items(reading).await {
        Ok(Some(linked)) => linked,
        Ok(None) => return settled,
        Err(why) => {
            eprintln!("bugsink-issues: not resolving closed issues: {why}");
            return settled;
        }
    };
    let named: BTreeSet<&str> = linked.iter().map(|l| l.issue.as_str()).collect();
    for issue in open.iter().filter(|i| named.contains(i.id.as_str())) {
        let history = match reading.bugsink.history(issue).await {
            Ok(history) => history,
            Err(why) => {
                eprintln!("bugsink-issues: {why}");
                continue;
            }
        };
        let unmuted_at = match last_unmuted(&history) {
            Ok(at) => at,
            Err(why) => {
                eprintln!("bugsink-issues: {}: {why}", issue.friendly_id);
                continue;
            }
        };
        let state = Open {
            id: issue.id.clone(),
            generation: generation(&history),
            unmuted_at,
        };
        let name = &issue.friendly_id;
        let done = match decide(&state, &linked) {
            Verdict::Leave => continue,
            Verdict::Resolve { proof } if !reading.live => {
                eprintln!("bugsink-issues: dry run, would resolve {name} for {proof}");
                Ok(())
            }
            Verdict::Mute { proof } if !reading.live => {
                eprintln!("bugsink-issues: dry run, would mute {name} for {proof}");
                Ok(())
            }
            Verdict::Resolve { proof } => {
                reading
                    .bugsink
                    .resolve_issue(issue, resolve_comment(&proof))
                    .await
            }
            Verdict::Mute { proof } => {
                reading
                    .bugsink
                    .mute_until(issue, mute_comment(&proof), MUTE_WAKE_EVENTS)
                    .await
            }
        };
        settled.insert(issue.id.clone());
        match done {
            Ok(()) if reading.live => eprintln!("bugsink-issues: settled {name}"),
            Ok(()) => {}
            Err(why) => eprintln!("bugsink-issues: {why}"),
        }
    }
    settled
}

#[scan]
pub async fn scan(scanner: &Scanner) -> Result<Vec<Scanned<Unaddressed>>, StepError> {
    let dir = scanner.get::<Transcripts>()?;
    let read = read(&dir.0)?;
    let shown = dir.0.display();
    if read.skipped.not_json > 0 {
        eprintln!(
            "{shown}: skipped {} lines that were not JSON",
            read.skipped.not_json
        );
    }
    if read.skipped.undated > 0 {
        eprintln!(
            "{shown}: skipped {} lines with no usable timestamp",
            read.skipped.undated
        );
    }
    if read.skipped.no_id > 0 {
        eprintln!(
            "{shown}: skipped {} failed results with no id",
            read.skipped.no_id
        );
    }
    ship_from(scanner, &read.errors).await?;

    let reader = scanner.get::<BugsinkReader>()?;
    let Some(reading) = &reader.0 else {
        eprintln!("bugsink-issues: BUGSINK_API_TOKEN or BUGSINK_DSN is not set, skipping");
        return Ok(vec![]);
    };
    let bugsink = &reading.bugsink;
    let failed = StepError;
    let open: Vec<Issue> = bugsink
        .open_issues()
        .await
        .map_err(failed)?
        .into_iter()
        .filter(|issue| !issue.resolved && !issue.muted)
        .collect();
    let settled = settle_closed(reading, &open).await;
    let mut found = vec![];
    for issue in open {
        if settled.contains(&issue.id) {
            continue;
        }
        let tags = bugsink.tags(&issue).await.map_err(failed)?;
        let labels = match labels(&tags) {
            Ok(labels) => labels,
            Err(why) => {
                eprintln!("bugsink-issues: skipping {}: {why}", issue.friendly_id);
                continue;
            }
        };
        if !unaddressed(&issue, &labels.class) {
            continue;
        }
        let history = bugsink.history(&issue).await.map_err(failed)?;
        let events = bugsink.events(&issue).await.map_err(failed)?;
        let when = match seen(&events) {
            Ok((first, last)) => (first, last, false),
            Err(why) => {
                eprintln!(
                    "bugsink-issues: {} has no event times ({why}), dating it by Bugsink ingest time",
                    issue.friendly_id
                );
                (issue.first_seen.clone(), issue.last_seen.clone(), true)
            }
        };
        let link = bugsink.issue_url(&issue);
        found.push(scanned(
            &issue,
            &labels,
            generation(&history),
            when,
            link,
            reading.destination,
        ));
    }
    Ok(found)
}

#[derive(Serialize, Deserialize)]
pub struct Facts {
    pub target: Slug,
    pub service: Slug,
    pub tool: Slug,
    pub class: Slug,
    pub count: u64,
    pub generation: u64,
    pub body: Untrusted<String>,
}

pub fn facts(event: &Unaddressed) -> Facts {
    facts_for(event, Destination::Github)
}

/// The facts of a filing to `destination`: GitHub files to the repository, skift to the project
/// of the same name, the way every other task target does.
pub fn facts_for(event: &Unaddressed, destination: Destination) -> Facts {
    let surfaces: Vec<String> = event
        .surfaces
        .iter()
        .map(|s| format!("{} ({})", s.name, s.count))
        .collect();
    let basis = if event.ingest_dated {
        " (Bugsink ingest time)"
    } else {
        ""
    };
    let mut header = format!(
        "service: {}\ntool: {}\nclass: {}\nevents: {}\nfirst seen: {}{basis}\nlast seen: {}{basis}\nsurfaces: {}\nsessions: {}\n",
        event.service,
        event.tool,
        event.class,
        event.count,
        event.first_seen,
        event.last_seen,
        surfaces.join(", "),
        event.sessions,
    );
    if event.generation > 0 {
        header.push_str(&format!(
            "regressions: {} (came back after being resolved)\n",
            event.generation
        ));
    }
    header.push_str(&format!("bugsink: {}\n\nreason:\n", event.link));
    Facts {
        target: match destination {
            Destination::Github => owner_of(&event.service),
            Destination::Skift => task_target_of(&event.service),
        },
        service: event.service.clone(),
        tool: event.tool.clone(),
        class: event.class.clone(),
        count: event.count,
        generation: event.generation,
        body: Untrusted::join(&header, &event.reason),
    }
}

#[workflow(
    on = Unaddressed,
    key = "bugsink:{issue}:{generation}",
    intent = "File one issue per Bugsink issue of failed tool calls that nobody has resolved or muted.",
    may = [File],
    runs_per_hour = 1000,
    scan = scan,
    decide = policy,
)]
pub async fn bugsink_issues(cx: &Cx, event: &Unaddressed) -> Result<Facts, Halt> {
    let reader = cx.get::<BugsinkReader>()?;
    let destination = reader.0.as_ref().map(|r| r.destination).unwrap_or_default();
    Ok(facts_for(event, destination))
}

pub fn policy(facts: &Facts) -> Vec<Effect> {
    let Facts {
        target,
        service,
        tool,
        class,
        count,
        generation,
        body,
    } = facts;
    let title = if *generation > 0 {
        title!(
            "Brent: {}/{} {} regressed ({} events)",
            service,
            tool,
            class,
            count
        )
    } else {
        title!("Brent: {}/{} {} ({} events)", service, tool, class, count)
    };
    vec![Effect::File {
        title,
        target: target.clone(),
        body: body.clone(),
    }]
}
