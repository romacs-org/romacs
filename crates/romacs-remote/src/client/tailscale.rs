//! Tailscale peer discovery and `~/.ssh/config` host listing.
use std::collections::BTreeSet;
use std::ffi::OsString;
use std::fs;
use std::io::Write;
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
use std::path::PathBuf;
use std::process::Command;
use std::time::{SystemTime, UNIX_EPOCH};

use crate::endpoint::Endpoint;

use super::link::Attempt;

const UNREACHABLE_TTL_SECS: u64 = 600;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum EndpointState {
    Reachable(Endpoint),
    Unreachable,
    Missing,
}

fn now_epoch_secs() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs())
}

fn endpoint_cache_path() -> Option<PathBuf> {
    endpoint_cache_under(std::env::var_os("XDG_CACHE_HOME"), std::env::var_os("HOME"))
}

/// The endpoint cache under `CACHE_HOME`, else under HOME's `.cache`. Entries
/// hold tokens, so a base that is not absolute, and so names a place under
/// the working directory, is as good as none.
fn endpoint_cache_under(cache_home: Option<OsString>, home: Option<OsString>) -> Option<PathBuf> {
    let absolute = |base: Option<OsString>| base.map(PathBuf::from).filter(|base| base.is_absolute());
    let base = absolute(cache_home).or_else(|| Some(absolute(home)?.join(".cache")))?;
    Some(base.join("romacs/remote-endpoints.json"))
}

pub fn load_endpoint_state(key: &str) -> EndpointState {
    let Some(path) = endpoint_cache_path() else { return EndpointState::Missing };
    let Ok(text) = fs::read_to_string(path) else { return EndpointState::Missing };
    let Ok(root) = serde_json::from_str::<serde_json::Value>(&text) else { return EndpointState::Missing };
    let Some(entry) = root.get(key) else { return EndpointState::Missing };
    if let Some(until) = entry.get("unreachable_until").and_then(serde_json::Value::as_u64) {
        return if until > now_epoch_secs() { EndpointState::Unreachable } else { EndpointState::Missing };
    }
    Endpoint::from_json(entry).map_or(EndpointState::Missing, EndpointState::Reachable)
}

fn write_endpoint_entry(key: &str, value: serde_json::Value) {
    let Some(path) = endpoint_cache_path() else { return };
    if let Some(parent) = path.parent() {
        let _ = fs::DirBuilder::new().recursive(true).mode(0o700).create(parent);
    }
    let mut map = fs::read_to_string(&path)
        .ok()
        .and_then(|t| serde_json::from_str::<serde_json::Map<String, serde_json::Value>>(&t).ok())
        .unwrap_or_default();
    map.insert(key.to_owned(), value);
    let tmp = path.with_extension("tmp");
    if let Ok(mut f) = fs::OpenOptions::new().write(true).create(true).truncate(true).mode(0o600).open(&tmp)
        && f.write_all(serde_json::Value::Object(map).to_string().as_bytes()).is_ok()
    {
        let _ = fs::rename(tmp, path);
    }
}

pub fn save_cached_endpoint(key: &str, endpoint: Endpoint) { write_endpoint_entry(key, endpoint.to_json()); }

pub fn mark_endpoint_unreachable(key: &str) {
    write_endpoint_entry(key, serde_json::json!({ "unreachable_until": now_epoch_secs() + UNREACHABLE_TTL_SECS }));
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TailscalePeer {
    pub name: String,
    pub dns_name: String,
    pub ip: String,
    pub os: String,
    pub online: bool,
    pub relay: String,
}

/// The live and offline peers in what `tailscale status --json` printed.
pub fn parse_tailscale_peers(status: &[u8]) -> Vec<TailscalePeer> {
    let Ok(val) = serde_json::from_slice::<serde_json::Value>(status) else {
        return Vec::new();
    };
    let Some(peers) = val.get("Peer").and_then(|v| v.as_object()) else {
        return Vec::new();
    };
    let mut list = Vec::new();
    for (_key, peer) in peers {
        let name = peer.get("HostName").and_then(|v| v.as_str()).unwrap_or("").to_owned();
        if name.is_empty() {
            continue;
        }
        let dns_name = peer
            .get("DNSName")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim_end_matches('.')
            .to_owned();
        let ip = peer
            .get("TailscaleIPs")
            .and_then(|v| v.as_array())
            .and_then(|arr| arr.first())
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_owned();
        let os = peer.get("OS").and_then(|v| v.as_str()).unwrap_or("").to_owned();
        let online = peer.get("Online").and_then(serde_json::Value::as_bool).unwrap_or(false);
        let relay = peer.get("Relay").and_then(|v| v.as_str()).unwrap_or("").to_owned();
        list.push(TailscalePeer { name, dns_name, ip, os, online, relay });
    }
    list.sort_by(|a, b| b.online.cmp(&a.online).then_with(|| a.name.cmp(&b.name)));
    list
}

/// Resolve a Tailscale peer's IPv4 address by short name or DNS name.
pub fn resolve_tailscale_ip(attempt: &Attempt, host: &str) -> Option<String> {
    let needle = host.trim_end_matches('.');
    let status = attempt.output(Command::new("tailscale").args(["status", "--json"]))?;
    parse_tailscale_peers(&status)
        .into_iter()
        .find(|p| p.name.eq_ignore_ascii_case(needle) || p.dns_name.eq_ignore_ascii_case(needle) || p.ip == needle)
        .map(|p| p.ip)
}

/// Extract concrete `Host` aliases from `~/.ssh/config` (skipping wildcards).
pub fn discover_ssh_config_hosts() -> Vec<String> {
    let Some(home) = std::env::var_os("HOME") else { return Vec::new() };
    let path = PathBuf::from(home).join(".ssh/config");
    let Ok(text) = fs::read_to_string(path) else { return Vec::new() };
    let mut hosts = BTreeSet::new();
    for line in text.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let mut parts = trimmed.split_whitespace();
        let Some(kw) = parts.next() else { continue };
        if !kw.eq_ignore_ascii_case("host") {
            continue;
        }
        for alias in parts {
            if !alias.contains('*') && !alias.contains('?') && !alias.starts_with('!') {
                hosts.insert(alias.to_owned());
            }
        }
    }
    hosts.into_iter().collect()
}

#[cfg(test)]
mod tests {
    use std::path::PathBuf;

    use super::endpoint_cache_under;

    #[test]
    fn endpoint_cache_requires_absolute_base() {
        let cache = |cache_home: Option<&str>, home: Option<&str>| {
            endpoint_cache_under(cache_home.map(Into::into), home.map(Into::into))
        };
        let in_cache_home = Some(PathBuf::from("/c/romacs/remote-endpoints.json"));
        let in_home = Some(PathBuf::from("/h/.cache/romacs/remote-endpoints.json"));
        let unusable = [None, Some(""), Some("rel"), Some("./rel")];
        assert_eq!(cache(Some("/c"), Some("/h")), in_cache_home);
        for bad in unusable {
            assert_eq!(cache(Some("/c"), bad), in_cache_home, "HOME {bad:?}");
            assert_eq!(cache(bad, Some("/h")), in_home, "XDG_CACHE_HOME {bad:?}");
            for home in unusable {
                assert_eq!(cache(bad, home), None, "XDG_CACHE_HOME {bad:?}, HOME {home:?}");
            }
        }
    }
}
