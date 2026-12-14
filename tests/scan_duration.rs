//! The daemon logs one line per workflow scan with how long it took.

use std::io::Write;
use std::sync::{Arc, Mutex};

use almanac::prelude::*;
use almanac::runtime::Runtime;
use almanac::store::MemoryStore;
use brined_almanac::providers;
use brined_almanac::transcript::Transcripts;
use brined_almanac::workflows;

#[derive(Clone, Default)]
struct Captured(Arc<Mutex<Vec<u8>>>);

impl Write for Captured {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        self.0.lock().unwrap().extend_from_slice(buf);
        Ok(buf.len())
    }
    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

#[tokio::test]
async fn every_workflow_scan_logs_its_duration_under_its_own_name() {
    let logs = Captured::default();
    let writer = logs.clone();
    let subscriber = tracing_subscriber::fmt()
        .with_writer(move || writer.clone())
        .with_ansi(false)
        .finish();
    let _installed = tracing::subscriber::set_default(subscriber);

    // With no tokens and no directories set, every scan finds nothing and reads no network.
    let transcripts = tempfile::tempdir().unwrap();
    let none = |_: &str| None;
    let providers = Providers::new()
        .provide::<dyn Tracker>(Arc::new(providers::LogTracker))
        .provide(Arc::new(providers::host_reports_from(none)))
        .provide(Arc::new(providers::alerts_client_from(none)))
        .provide(Arc::new(
            providers::bugsink_client_from(none, false).unwrap(),
        ))
        .provide(Arc::new(
            providers::bugsink_reader_from(none, false).unwrap(),
        ))
        .provide(Arc::new(Transcripts(transcripts.path().to_path_buf())));
    let runtime =
        Runtime::new(workflows::all(), providers).with_store(Arc::new(MemoryStore::default()));

    runtime.backfill(None).await.unwrap();

    let logs = String::from_utf8(logs.0.lock().unwrap().clone()).unwrap();
    let timed: Vec<&str> = logs
        .lines()
        .filter(|line| line.contains("workflow scan finished"))
        .collect();
    let names: Vec<&str> = workflows::all().iter().map(|w| w.name()).collect();
    assert_eq!(timed.len(), names.len(), "{logs}");
    for (line, name) in timed.iter().zip(&names) {
        assert!(line.contains(&format!("workflow=\"{name}\"")), "{line}");
        assert!(line.contains("seconds="), "{line}");
        assert!(line.contains("ok=true"), "{line}");
    }
}
