//! A skift on loopback that keeps its nodes. It answers the calls the tracker and the node reader
//! make, in the wire's own spelling (snake_case fields, `next_page_token`), and remembers them.

use std::collections::BTreeSet;
use std::sync::{Arc, Mutex};

use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::TcpListener;

#[derive(Default)]
struct State {
    projects: BTreeSet<String>,
    nodes: Vec<Value>,
    calls: Vec<(String, Value)>,
    /// The `created_at` the next node gets.
    clock: String,
    /// Makes `ListNodes` answer with a Connect error.
    broken: bool,
    /// Makes `ListNodes` of these projects answer with a Connect error.
    broken_projects: BTreeSet<String>,
    /// Makes `ListNodes` of a project nothing created answer `not_found`, as the live service does.
    strict_projects: bool,
    /// Projects that are archived. The live service refuses to list or write one.
    archived: BTreeSet<String>,
    /// Makes `ApplyPatch` answer with a Connect error.
    refuses_writes: bool,
}

pub struct Skift {
    pub address: String,
    state: Arc<Mutex<State>>,
}

impl Skift {
    pub async fn serve() -> Skift {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = format!("http://{}", listener.local_addr().unwrap());
        let state: Arc<Mutex<State>> = Arc::new(Mutex::new(State {
            clock: "2026-12-11T09:00:00Z".to_string(),
            ..State::default()
        }));
        let shared = state.clone();
        tokio::spawn(async move {
            loop {
                let (socket, _) = listener.accept().await.unwrap();
                let state = shared.clone();
                tokio::spawn(async move {
                    let mut socket = BufReader::new(socket);
                    loop {
                        let mut line = String::new();
                        if socket.read_line(&mut line).await.unwrap_or(0) == 0 {
                            return;
                        }
                        let path = line.split(' ').nth(1).unwrap_or("").to_string();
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
                        let mut body = vec![0; length];
                        socket.read_exact(&mut body).await.unwrap();
                        let request: Value = serde_json::from_slice(&body).unwrap();
                        let (status, reply) = answer(&mut state.lock().unwrap(), &method, request);
                        let reply = reply.to_string();
                        let response = format!(
                            "HTTP/1.1 {status}\r\ncontent-type: application/json\r\ncontent-length: {}\r\n\r\n{reply}",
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
        Skift { address, state }
    }

    /// Sets the `created_at` of the nodes filed from now on.
    pub fn at(&self, created_at: &str) {
        self.state.lock().unwrap().clock = created_at.to_string();
    }

    pub fn break_listing(&self, broken: bool) {
        self.state.lock().unwrap().broken = broken;
    }

    /// Answers `not_found` for the listing of a project that holds no node and was not created.
    pub fn strict_projects(&self) {
        self.state.lock().unwrap().strict_projects = true;
    }

    /// Breaks the listing of one project only.
    pub fn break_project(&self, project: &str) {
        self.state
            .lock()
            .unwrap()
            .broken_projects
            .insert(project.to_string());
    }

    /// Archives a project, so listing its nodes or filing one answers `failed_precondition`.
    pub fn archive(&self, project: &str) {
        self.state
            .lock()
            .unwrap()
            .archived
            .insert(project.to_string());
    }

    pub fn refuse_writes(&self, refuse: bool) {
        self.state.lock().unwrap().refuses_writes = refuse;
    }

    /// What a person or worker does to a node: completes it (`done`) or drops it.
    pub fn finish(&self, reference: &str, status: &str) {
        let mut state = self.state.lock().unwrap();
        let node = state
            .nodes
            .iter_mut()
            .find(|n| n["reference"] == reference)
            .unwrap_or_else(|| panic!("no node {reference}"));
        node["status"] = json!(status);
    }

    /// Adds a node as if it had been filed, in `project`, with these labels.
    pub fn add(&self, project: &str, body: &str, labels: &[&str]) {
        let mut state = self.state.lock().unwrap();
        let number = state
            .nodes
            .iter()
            .filter(|n| n["project"] == json!(project))
            .count()
            + 1;
        let node = json!({
            "project": project,
            "number": number.to_string(),
            "reference": format!("{project}#{number}"),
            "status": "open",
            "created_at": state.clock,
            "body": body,
            "labels": labels,
        });
        state.nodes.push(node);
    }

    /// Adds a node with a title, and no body when `body` is `None`, as one imported from another
    /// backlog arrives.
    pub fn add_titled(&self, project: &str, title: &str, body: Option<&str>, labels: &[&str]) {
        self.add(project, body.unwrap_or_default(), labels);
        let mut state = self.state.lock().unwrap();
        let node = state.nodes.last_mut().expect("just added");
        node["title"] = json!(title);
        if body.is_none() {
            node.as_object_mut().unwrap().remove("body");
        }
    }

    /// Every node, in the order filed.
    pub fn nodes(&self) -> Vec<Value> {
        self.state.lock().unwrap().nodes.clone()
    }

    /// How many calls of `method` came in.
    pub fn count(&self, method: &str) -> usize {
        let state = self.state.lock().unwrap();
        state.calls.iter().filter(|(m, _)| m == method).count()
    }
}

fn answer(state: &mut State, method: &str, request: Value) -> (&'static str, Value) {
    state.calls.push((method.to_string(), request.clone()));
    let project = request["project"].as_str().unwrap_or_default().to_string();
    match method {
        "GetProject" if state.projects.contains(&project) => ("200 OK", json!({"project": {}})),
        "GetProject" => ("404 Not Found", json!({"code": "not_found"})),
        "CreateProject" => {
            state
                .projects
                .insert(request["slug"].as_str().unwrap().to_string());
            ("200 OK", json!({"project": {}}))
        }
        "ListNodes" if state.archived.contains(&project_filter(&request)) => archived(),
        "ApplyPatch" if state.archived.contains(&project) => archived(),
        "ApplyPatch" if state.refuses_writes => {
            ("503 Service Unavailable", json!({"code": "unavailable"}))
        }
        "ListNodes"
            if state.broken || state.broken_projects.contains(&project_filter(&request)) =>
        {
            ("503 Service Unavailable", json!({"code": "unavailable"}))
        }
        "ListNodes" if state.strict_projects && unknown_project(state, &request) => (
            "404 Not Found",
            json!({"code": "not_found", "message": "project not found"}),
        ),
        "ListNodes" => ("200 OK", list(state, &request)),
        "ApplyPatch" => {
            let op = &request["ops"][0];
            let mut node = op["createNode"].clone();
            assert!(node.is_object(), "the fake only files nodes: {op}");
            let number = state
                .nodes
                .iter()
                .filter(|n| n["project"] == json!(project))
                .count()
                + 1;
            node["project"] = json!(project);
            node["number"] = json!(number.to_string());
            node["reference"] = json!(format!("{project}#{number}"));
            node["status"] = json!("open");
            node["created_at"] = json!(state.clock);
            state.nodes.push(node.clone());
            ("200 OK", json!({"nodes": [node]}))
        }
        _ => ("404 Not Found", json!({"code": "unimplemented"})),
    }
}

fn archived() -> (&'static str, Value) {
    (
        "400 Bad Request",
        json!({"code": "failed_precondition", "message": "project is archived"}),
    )
}

fn project_filter(request: &Value) -> String {
    request["filter"]["projects"][0]
        .as_str()
        .unwrap_or_default()
        .to_string()
}

/// The live service answers `not_found` for a project that does not exist. A project exists once
/// it is created or holds a node.
fn unknown_project(state: &State, request: &Value) -> bool {
    request["filter"]["projects"].as_array().is_some_and(|all| {
        all.iter().filter_map(Value::as_str).any(|p| {
            !state.projects.contains(p) && !state.nodes.iter().any(|n| n["project"] == json!(p))
        })
    })
}

/// Skift's `NodeFilter` for the fields the tracker and the reader send, paged by offset.
fn list(state: &State, request: &Value) -> Value {
    let filter = &request["filter"];
    let strings = |value: &Value| -> Vec<String> {
        value
            .as_array()
            .map(|all| {
                all.iter()
                    .filter_map(|v| v.as_str().map(String::from))
                    .collect()
            })
            .unwrap_or_default()
    };
    let (projects, all, any) = (
        strings(&filter["projects"]),
        strings(&filter["labels"]),
        strings(&filter["anyLabels"]),
    );
    let status = filter["status"]
        .as_str()
        .map(|s| s.trim_start_matches("STATUS_").to_lowercase());
    let found: Vec<&Value> = state
        .nodes
        .iter()
        .filter(|node| {
            let labels = strings(&node["labels"]);
            projects.iter().any(|p| node["project"] == json!(p))
                && all.iter().all(|l| labels.contains(l))
                && (any.is_empty() || any.iter().any(|l| labels.contains(l)))
                && status.as_ref().is_none_or(|s| node["status"] == json!(s))
        })
        .collect();
    let size = request["pageSize"].as_u64().unwrap_or(50).max(1) as usize;
    let from: usize = request["pageToken"]
        .as_str()
        .and_then(|t| t.parse().ok())
        .unwrap_or(0);
    let page: Vec<&Value> = found.iter().skip(from).take(size).copied().collect();
    let next = if from + size < found.len() {
        (from + size).to_string()
    } else {
        String::new()
    };
    json!({"nodes": page, "next_page_token": next})
}
