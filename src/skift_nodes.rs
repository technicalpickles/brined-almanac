//! Reads the skift nodes bugsink-issues filed, as the same `Linked` items resolve-on-close reads
//! from GitHub issues, so `resolve_on_close::decide` keeps one rule for both.
//!
//! What skift's API gives (checked 2026-12-13 against the pinned `skift` crate and the live
//! service): a node has `number`, `status` (`open`, `done` or `dropped`), `labels`, `body` (full
//! view only) and `created_at`. It has no completion or drop time, so a closed node's `at` is its
//! creation time, which can only make a not-planned close mute less, never more.
//!
//! Everything parsed here came out of a node body that quotes transcript text, so none of it is
//! trusted past what `cutover::header` already allows: the lines before the first blank line.
//! The `almanac-key:` label cannot vouch for the body: upstream's tracker derives it from the
//! effect's run id, which does not name the Bugsink issue or its generation.

use serde_json::{Value, json};
use skift::client::Connect;
use time::OffsetDateTime;
use time::format_description::well_known::Rfc3339;

use crate::cutover::{Linked, Reason, Standing, bugsink_link_in_body, generation_in_body};

/// The label every node almanac files carries.
const LABEL: &str = "almanac";
const PAGE: u32 = 100;

/// A read-only client for the nodes in skift.
pub struct Nodes {
    client: Connect,
}

impl Nodes {
    /// `address` is skift's `http(s)://` URL or unix socket path, as the tracker takes it.
    pub fn new(address: &str) -> Result<Nodes, String> {
        Ok(Nodes {
            client: Connect::new(address).map_err(|err| err.0)?,
        })
    }

    /// Every `almanac` node in `project`, in any status, that links a Bugsink issue. A failed
    /// page fails the whole read: a half-read project would let an older item look newest.
    pub async fn linked(&self, project: &str) -> Result<Vec<Linked>, String> {
        let filter = json!({"projects": [project], "labels": [LABEL]});
        let mut out = Vec::new();
        for node in self.list(project, filter, "VIEW_FULL", false).await? {
            out.extend(linked_from(project, &node)?);
        }
        Ok(out)
    }

    /// The titles of the open `almanac` nodes in `project`. A project skift has never heard of
    /// has none, since the tracker creates it on the first filing. Any other failure, and any
    /// failed page, fails the read, so a caller never takes a half-read list for the whole one.
    pub async fn open_titles(&self, project: &str) -> Result<Vec<String>, String> {
        let filter = json!({"projects": [project], "labels": [LABEL], "status": "STATUS_OPEN"});
        let nodes = self.list(project, filter, "VIEW_SUMMARY", true).await?;
        Ok(nodes
            .iter()
            .filter_map(|node| node["title"].as_str().map(str::to_string))
            .collect())
    }

    /// Every page of `ListNodes` for `filter`.
    async fn list(
        &self,
        project: &str,
        filter: Value,
        view: &str,
        missing_is_empty: bool,
    ) -> Result<Vec<Value>, String> {
        let mut out = Vec::new();
        let mut token = String::new();
        loop {
            let list = json!({
                "filter": filter,
                "pageSize": PAGE,
                "pageToken": token,
                "view": view,
            });
            let page = match self.client.call("ListNodes", &list).await {
                Ok(page) => page,
                Err(failure) if missing_is_empty && failure.is_not_found() => return Ok(vec![]),
                Err(failure) => {
                    return Err(failure.during(&format!("listing the nodes of {project}")).0);
                }
            };
            out.extend(page["nodes"].as_array().cloned().unwrap_or_default());
            // The wire says `next_page_token`; the camel-case spelling is proto-JSON's other form.
            let next = page["next_page_token"]
                .as_str()
                .or(page["nextPageToken"].as_str())
                .unwrap_or_default();
            if next.is_empty() {
                return Ok(out);
            }
            token = next.to_string();
        }
    }
}

fn field<'a>(node: &'a Value, snake: &str, camel: &str) -> &'a Value {
    if node[snake].is_null() {
        &node[camel]
    } else {
        &node[snake]
    }
}

/// The `Linked` item a node is, or `None` when its body links no Bugsink issue. A body whose
/// `regressions:` line is not a count gets no generation, so it counts as the newest item but can
/// never resolve or mute anything.
pub fn linked_from(project: &str, node: &Value) -> Result<Option<Linked>, String> {
    let Some(body) = node["body"].as_str() else {
        return Ok(None);
    };
    let Some(issue) = bugsink_link_in_body(body) else {
        return Ok(None);
    };
    let number = match &node["number"] {
        Value::String(n) => n.parse::<u64>().ok(),
        other => other.as_u64(),
    }
    .ok_or_else(|| format!("a node in {project} has no number"))?;
    let reference = format!("{project}#{number}");
    let created = field(node, "created_at", "createdAt")
        .as_str()
        .and_then(|at| OffsetDateTime::parse(at, &Rfc3339).ok())
        .ok_or_else(|| format!("{reference} has no readable creation time"))?;
    let standing = match node["status"].as_str() {
        Some("done") => Standing::Closed {
            reason: Some(Reason::Completed),
            at: created,
        },
        Some("dropped") => Standing::Closed {
            reason: Some(Reason::NotPlanned),
            at: created,
        },
        _ => Standing::Open,
    };
    Ok(Some(Linked {
        url: reference,
        number,
        issue,
        generation: generation_in_body(body),
        created_at: created,
        standing,
    }))
}
