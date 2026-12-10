//! `task:` targets reach skift under the bare project name, with the key label the taskwarrior
//! import carried over, so a task the import already brought across is not filed twice.
use std::sync::{Arc, Mutex};

use almanac::prelude::*;
use almanac::testing::FakeTracker;
use brined_almanac::routing::ProjectTargets;
use serde_json::{Value, json};
use skift::SkiftTracker;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::TcpListener;

/// The first 16 hex of SHA-256("run-1:0"), as `bin/skift-import-taskwarrior` in dotfiles labels
/// a task whose `almanac_key` is `run-1:0`.
const IMPORTED_LABEL: &str = "almanac-key:51083ea92b5ca020";

fn body() -> Untrusted<String> {
    Untrusted::new("synthetic body".to_string())
}

type Calls = Arc<Mutex<Vec<(String, Value)>>>;

/// A skift that knows every project and answers `ListNodes` with one node when `filed` is set.
async fn fake_skift(filed: bool) -> (String, Calls) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let calls: Calls = Arc::default();
    let log = calls.clone();
    tokio::spawn(async move {
        loop {
            let (socket, _) = listener.accept().await.unwrap();
            let log = log.clone();
            tokio::spawn(async move {
                let mut socket = BufReader::new(socket);
                loop {
                    let mut request_line = String::new();
                    if socket.read_line(&mut request_line).await.unwrap_or(0) == 0 {
                        return;
                    }
                    let path = request_line.split(' ').nth(1).unwrap_or("").to_string();
                    let method = path.rsplit('/').next().unwrap_or("").to_string();
                    let mut length = 0;
                    loop {
                        let mut header = String::new();
                        socket.read_line(&mut header).await.unwrap();
                        let header = header.trim_end();
                        if header.is_empty() {
                            break;
                        }
                        let (name, value) = header.split_once(':').unwrap();
                        if name.eq_ignore_ascii_case("content-length") {
                            length = value.trim().parse().unwrap();
                        }
                    }
                    let mut request = vec![0; length];
                    socket.read_exact(&mut request).await.unwrap();
                    let reply = match method.as_str() {
                        "ListNodes" if filed => json!({"nodes": [{"ref": "#1"}]}),
                        "ListNodes" => json!({"nodes": []}),
                        _ => json!({}),
                    };
                    log.lock()
                        .unwrap()
                        .push((method, serde_json::from_slice(&request).unwrap()));
                    let reply = reply.to_string();
                    let response = format!(
                        "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\n\r\n{reply}",
                        reply.len()
                    );
                    socket
                        .get_mut()
                        .write_all(response.as_bytes())
                        .await
                        .unwrap();
                }
            });
        }
    });
    (format!("http://{address}"), calls)
}

fn methods(calls: &Calls) -> Vec<String> {
    calls
        .lock()
        .unwrap()
        .iter()
        .map(|(m, _)| m.clone())
        .collect()
}

fn request(calls: &Calls, method: &str) -> Value {
    calls
        .lock()
        .unwrap()
        .iter()
        .find(|(m, _)| m == method)
        .unwrap_or_else(|| panic!("no {method} call"))
        .1
        .clone()
}

#[tokio::test]
async fn a_task_target_files_into_the_bare_project_with_the_imported_key_label() {
    let (address, calls) = fake_skift(false).await;
    let tracker = ProjectTargets(SkiftTracker::new(&address).unwrap());
    let target: Slug = "task:homelab.backup".parse().unwrap();
    tracker
        .file("run-1:0", &target, "title", &body())
        .await
        .unwrap();

    assert_eq!(
        methods(&calls),
        ["GetProject", "ListNodes", "ApplyPatch"],
        "looks up the project, checks for the key, then files"
    );
    assert_eq!(request(&calls, "GetProject")["project"], "homelab.backup");
    let lookup = request(&calls, "ListNodes");
    assert_eq!(lookup["filter"]["projects"], json!(["homelab.backup"]));
    assert_eq!(
        lookup["filter"]["labels"],
        json!(["almanac", IMPORTED_LABEL])
    );
    let patch = request(&calls, "ApplyPatch");
    assert_eq!(patch["project"], "homelab.backup");
    assert_eq!(
        patch["ops"][0]["createNode"]["labels"],
        json!(["almanac", IMPORTED_LABEL, "untrusted-input"])
    );
}

#[tokio::test]
async fn a_task_the_import_already_brought_across_is_not_filed_again() {
    let (address, calls) = fake_skift(true).await;
    let tracker = ProjectTargets(SkiftTracker::new(&address).unwrap());
    let target: Slug = "task:picklehome".parse().unwrap();
    tracker
        .file("run-1:0", &target, "title", &body())
        .await
        .unwrap();
    assert_eq!(methods(&calls), ["GetProject", "ListNodes"]);
}

#[tokio::test]
async fn ask_and_resolve_also_get_the_bare_project() {
    let inner = FakeTracker::default();
    let tracker = ProjectTargets(inner.clone());
    let target: Slug = "task:picklehome".parse().unwrap();
    tracker
        .ask("k", &target, None, "question?", &body())
        .await
        .unwrap();
    tracker
        .resolve("k", &target, &Resolving::Filed(vec![]), "evidence")
        .await
        .unwrap();
    assert_eq!(inner.filed.lock().unwrap()[0].1, "picklehome");
    assert_eq!(inner.resolved.lock().unwrap()[0].target, "picklehome");
}

#[tokio::test]
async fn a_target_without_the_task_prefix_is_refused_before_skift_sees_it() {
    let inner = FakeTracker::default();
    let tracker = ProjectTargets(inner.clone());
    let target: Slug = "technicalpickles/brineworks".parse().unwrap();
    let err = tracker
        .file("k", &target, "title", &body())
        .await
        .unwrap_err();
    assert!(err.0.contains("not a task target"), "{}", err.0);
    assert!(inner.filed.lock().unwrap().is_empty());
}

#[tokio::test]
async fn the_skift_check_reads_one_page_of_nodes() {
    let (address, calls) = fake_skift(false).await;
    brined_almanac::providers::skift_check(&address)
        .await
        .unwrap();
    assert_eq!(methods(&calls), ["ListNodes"]);
    assert_eq!(request(&calls, "ListNodes")["pageSize"], 1);
}

#[tokio::test]
async fn the_skift_check_fails_when_nothing_answers() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = format!("http://{}", listener.local_addr().unwrap());
    drop(listener);
    let err = brined_almanac::providers::skift_check(&address)
        .await
        .unwrap_err();
    assert!(err.contains("could not be reached"), "{err}");
}
