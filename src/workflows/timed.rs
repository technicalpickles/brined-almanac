//! Times each workflow's scan. Upstream logs how long a whole tick took, which cannot say which
//! scan the time went to.

use std::time::Instant;

use almanac::prelude::*;
use almanac::providers::Requirement;
use almanac::workflow::{Decided, Found, Identity};
use serde_json::Value;

/// A workflow that logs how long each of its scans took, failed ones included. Everything else
/// is the workflow's own.
pub struct Timed(pub Box<dyn Registered>);

impl Registered for Timed {
    fn name(&self) -> &'static str {
        self.0.name()
    }
    fn intent(&self) -> &'static str {
        self.0.intent()
    }
    fn kind(&self) -> &'static str {
        self.0.kind()
    }
    fn handles(&self, kind: &str) -> bool {
        self.0.handles(kind)
    }
    fn runs_per_hour(&self) -> u32 {
        self.0.runs_per_hour()
    }
    fn may(&self) -> &'static [EffectKind] {
        self.0.may()
    }
    fn agent_names(&self) -> Vec<&'static str> {
        self.0.agent_names()
    }
    fn requirements(&self) -> Vec<Requirement> {
        self.0.requirements()
    }
    fn identify(&self, payload: &Value) -> Result<Identity, Malformed> {
        self.0.identify(payload)
    }
    fn execute<'a>(
        &'a self,
        cx: &'a Cx,
        payload: &'a Value,
    ) -> BoxFuture<'a, Result<Decided, Halt>> {
        self.0.execute(cx, payload)
    }
    fn scan<'a>(&'a self, scanner: &'a Scanner) -> BoxFuture<'a, Result<Vec<Found>, StepError>> {
        Box::pin(async move {
            let started = Instant::now();
            let found = self.0.scan(scanner).await;
            tracing::info!(
                workflow = self.0.name(),
                seconds = started.elapsed().as_secs_f32(),
                ok = found.is_ok(),
                "workflow scan finished"
            );
            found
        })
    }
    fn manifest(&self) -> Value {
        self.0.manifest()
    }
}
