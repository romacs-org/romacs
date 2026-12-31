//! What a host's run is called: the harness it runs, and its id, by which an
//! editor's attachment reaches that run and no other.
//!
//! The run's note gives the id (`"hostRun"`), minted by the editor that
//! launches it. A host launched without one makes its own.

use super::{Config, Json, Store};
use serde_json::json;
use std::time::{SystemTime, UNIX_EPOCH};

fn host_run_id() -> String {
    let nanos = SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_nanos());
    format!("{}-{nanos}", std::process::id())
}

/// What the run's note says under KEY.
fn noted<'a>(config: &'a Config, key: &str) -> Option<&'a str> {
    config.note.as_ref()?.get(key)?.as_str()
}

pub(super) fn resolve_host_run(config: &Config) -> String {
    noted(config, "hostRun").filter(|run| !run.is_empty()).map_or_else(host_run_id, ToOwned::to_owned)
}

pub(super) fn resolve_harness(config: &Config) -> String {
    if let Some(h) = noted(config, "harness") {
        return h.to_owned();
    }
    if let Ok(text) = std::fs::read_to_string(config.dir.join("manifest.json"))
        && let Ok(doc) = serde_json::from_str::<Json>(&text)
        && let Some(h) = doc.get("harness").and_then(Json::as_str)
    {
        return h.to_owned();
    }
    "claude".to_owned()
}

/// The refusal of an attach REQUEST that names another run than HELD, the
/// host's. None when either is unknown: an older editor names no run.
pub(super) fn refused_run(request: &Json, held: Option<&str>) -> Option<Json> {
    let asked = request.pointer("/attach/run")?.as_str()?;
    let held = held?;
    (asked != held).then(|| json!({"refused": "run", "hostRun": held}))
}

impl Store {
    /// The run whose records these are, when a ring tracks it.
    pub(super) fn host_run(&self) -> Option<&str> {
        match self {
            Self::Ring(ring) | Self::Journal { ring: Some(ring), .. } => Some(ring.host_run()),
            Self::Journal { ring: None, .. } => None,
        }
    }
}
