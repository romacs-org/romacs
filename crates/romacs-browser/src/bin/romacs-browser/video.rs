//! Per-document video evidence. UI callbacks replace frame entries at commit.
//! IO requests keep weak references, so late responses cannot reach a new document.

use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::sync::{Arc, Mutex, OnceLock, Weak};

use cef::*;
use romacs_browser_proto::Push;
use serde_json::{Value, json};

use crate::client::identifier;
use crate::state::{self, Life, Profile};

mod playlist;

const MAX_URL: usize = 8192;
const MAX_ITEMS: usize = 32;
const MAX_FILES: usize = 12;

#[derive(Default)]
pub struct Documents {
    pub current: u64,
    pub sent: u64,
    pub frames: Frames,
}

#[derive(Clone, Default)]
pub struct Frames(Arc<Mutex<Registry>>);

#[derive(Default)]
struct Registry {
    documents: romacs_browser::video::Documents<Evidence>,
    cached: VecDeque<(String, BTreeMap<String, Evidence>)>,
}

#[derive(Default)]
struct Evidence {
    sources: BTreeMap<String, &'static str>,
    links: playlist::Links,
    files: BTreeSet<String>,
    playing: BTreeMap<i32, Playback>,
    blob_locations: BTreeMap<String, Option<String>>,
    reported_playback: bool,
    overflow: bool,
}

#[derive(Clone, Eq, Ord, PartialEq, PartialOrd)]
struct Playback {
    src: String,
    location: Option<String>,
}

#[derive(Clone)]
pub struct Capture {
    evidence: Weak<Mutex<Evidence>>,
    pending: OnceLock<Pending>,
}

#[derive(Clone)]
struct Pending {
    kind: &'static str,
    url: String,
    hls: Option<playlist::Body>,
}

fn location(frame: &Frame) -> Option<String> {
    let url = CefString::from(&frame.url()).to_string();
    web(&url).then_some(url)
}

impl Registry {
    // CEF destroys even a cached main frame's wrapper. Its globally unique
    // identifier returns on Back, while its children may never reattach.
    fn detach(&mut self, id: &str) {
        let Some(detached) = self.documents.detach(id) else { return };
        let mut saved = BTreeMap::new();
        let mut budget = 2 * MAX_ITEMS + 2 * playlist::MAX_LINKS;
        for (frame, entry) in detached {
            let Ok(mut data) = entry.lock() else { continue };
            let size = data.sources.len() + data.links.variants.len() + data.links.segments.len() + data.files.len();
            if (!data.sources.is_empty() || !data.files.is_empty()) && !data.overflow && size <= budget {
                budget -= size;
                data.playing.clear();
                saved.insert(frame, std::mem::take(&mut *data));
            }
        }
        if !saved.is_empty() {
            self.cached.push_front((id.to_owned(), saved));
            self.cached.truncate(3);
        }
    }

    fn restore(&mut self, id: &str) {
        if !self.documents.current(id) { return }
        let Some(index) = self.cached.iter().position(|(main, _)| main == id) else { return };
        let Some((_, saved)) = self.cached.remove(index) else { return };
        for (frame, old) in saved {
            let Some(entry) = self.documents.commit(frame) else { continue };
            let Ok(mut data) = entry.lock() else { continue };
            // The renderer can already have reported resumed playback.
            for (url, kind) in old.sources { data.record(url, kind); }
            data.link(old.links);
            for url in old.files { data.record(url, "file"); }
        }
    }
}

struct Snapshot {
    sources: Vec<Value>,
    playing: Vec<(String, Playback)>,
    players: Vec<String>,
}

impl Frames {
    pub fn clear(&self) {
        if let Ok(mut frames) = self.0.lock() { *frames = Registry::default(); }
    }

    pub fn bootstrap(&self) {
        if let Ok(mut frames) = self.0.lock() { frames.documents.bootstrap(); }
    }

    pub fn start(&self, frame: &Frame, main: bool, url: &str) {
        let id = identifier(frame);
        let Ok(mut frames) = self.0.lock() else { return };
        frames.documents.start(id, main, url);
    }

    pub fn capture(&self, frame: &Frame, initiator: &str) -> Option<Capture> {
        let id = identifier(frame);
        let main = frame.is_main() != 0;
        let mut frames = self.0.lock().ok()?;
        Some(Capture { evidence: frames.documents.capture(id, main, initiator)?, pending: OnceLock::new() })
    }

    pub fn playback(&self, frame: &Frame, args: &ListValue) {
        let id = identifier(frame);
        let player = args.int(0);
        let url = CefString::from(&args.string(1)).to_string();
        let location = location(frame);
        let Ok(mut frames) = self.0.lock() else { return };
        let Some(entry) = frames.documents.data(id) else { return };
        let Ok(mut evidence) = entry.lock() else { return };
        evidence.playing.remove(&player);
        let blob = url.strip_prefix("blob:").is_some_and(web);
        if web(&url) || blob {
            if evidence.playing.len() == MAX_ITEMS {
                evidence.overflow = true;
            } else {
                let location = if blob { evidence.first_location(&url, location) } else { location };
                evidence.reported_playback = true;
                evidence.playing.insert(player, Playback { src: url, location });
            }
        }
    }

    fn snapshot(&self, main: &str) -> Option<Snapshot> {
        let mut sources = Vec::new();
        let mut playing = Vec::new();
        let mut players = Vec::new();
        let frames = self.0.lock().ok()?;
        if !frames.documents.current(main) { return None }
        let mut active = Vec::new();
        let mut files = Vec::new();
        for (frame, evidence) in frames.documents.visible() {
            let evidence = evidence.lock().ok()?;
            if frame != main && evidence.reported_playback {
                players.push(frame.clone());
            }
            if evidence.overflow {
                if evidence.playing.is_empty() { continue }
                return None;
            }
            let rows = if evidence.playing.is_empty() { &mut sources } else { &mut active };
            if rows.len() + evidence.sources.len() > MAX_ITEMS * 2 {
                if evidence.playing.is_empty() { continue }
                return None;
            }
            for (url, kind) in &evidence.sources {
                rows.push(json!({ "frame": frame, "url": url, "kind": kind }));
            }
            for url in evidence.files.iter().take(MAX_FILES - files.len()) {
                files.push(json!({ "frame": frame, "url": url, "kind": "video" }));
            }
            for video in evidence.playing.values().collect::<BTreeSet<_>>() {
                playing.push((frame.clone(), video.clone()));
            }
            if active.len() + playing.len() > MAX_ITEMS * 2 { return None }
        }
        drop(frames);
        sources.append(&mut files);
        sources.truncate(MAX_ITEMS * 2 - active.len() - playing.len());
        active.append(&mut sources);
        Some(Snapshot { sources: active, playing, players })
    }
}

// Read CEF outside state::with and the evidence locks. In particular a player
// may have changed the history entry without a new load or playing event.
fn snapshot(page: u64) -> Option<String> {
    let browser = crate::requests::browser(page)?;
    let frame = browser.main_frame()?;
    let main = identifier(&frame);
    let url = CefString::from(&frame.url()).to_string();
    let (document, snapshot) = state::with(|helper| {
        let entry = helper.pages.get(&page)?;
        if !matches!(entry.life, Life::Open(Profile::Normal)) || !web(&url) || url != entry.state.url { return None }
        Some((entry.video.current, entry.video.frames.snapshot(&main)?))
    })??;
    // A chooser can outlive playback. Only consult live subframes that
    // actually played video, bounded by the committed frame registry.
    let locations: BTreeMap<_, _> = snapshot.players.into_iter().filter_map(|id| {
        let frame = browser.frame_by_identifier(Some(&CefString::from(id.as_str())))?;
        Some((id, location(&frame)?))
    }).collect();
    let playing: Vec<_> = snapshot.playing.into_iter().map(|(id, video)| {
        let mut row = json!({ "frame": id, "url": video.src, "main": id == main });
        let current = if id == main { Some(&url) } else { locations.get(&id) };
        if current.is_none() || current != video.location.as_ref() {
            row["locationChanged"] = Value::Bool(true);
        }
        if let Some(url) = current { row["frameUrl"] = Value::String(url.clone()); }
        row
    }).collect();
    let players: Vec<_> = locations.into_iter().map(|(frame, url)| json!({ "frame": frame, "frameUrl": url })).collect();
    Some(json!({ "url": url, "document": document, "sources": snapshot.sources,
                 "playing": playing, "players": players }).to_string())
}

pub fn reply(page: u64, request: u64) {
    let result = snapshot(page);
    state::with(|helper| {
        helper.push(&Push::Reply {
            request, ok: result.is_some(), result: result.unwrap_or_else(|| "Video sources unavailable".into()),
        });
    });
}

wrap_frame_handler! {
    pub struct Lifetime { frames: Frames }
    impl FrameHandler {
        fn on_frame_attached(&self, _browser: Option<&mut Browser>, frame: Option<&mut Frame>, reattached: i32) {
            let Some(frame) = frame else { return };
            let id = identifier(frame);
            let main = frame.is_main() != 0;
            let blank = !main && matches!(CefString::from(&frame.url()).to_string().as_str(), "" | "about:blank");
            let Ok(mut frames) = self.frames.0.lock() else { return };
            if main && reattached != 0 { frames.restore(&id); }
            if blank { frames.documents.commit(id); }
        }
        fn on_frame_detached(&self, _browser: Option<&mut Browser>, frame: Option<&mut Frame>) {
            if let Some(frame) = frame {
                let id = identifier(frame);
                if let Ok(mut frames) = self.frames.0.lock() { frames.detach(&id); }
            }
        }
    }
}

// Chromium supplies canonical URLs. Never return userinfo or arbitrary schemes.
fn web(url: &str) -> bool {
    url.len() <= MAX_URL && url.strip_prefix("https://").or_else(|| url.strip_prefix("http://"))
        .and_then(|rest| rest.split(['/', '?', '#']).next())
        .is_some_and(|authority| !authority.is_empty() && !authority.contains('@'))
}

// A file-like XHR is a manual choice only. MSE often uses the same MIME
// type and extension for initialization data and numbered pieces.
fn media_file(path: &str) -> bool {
    let name = path.rsplit('/').next().unwrap_or_default().to_ascii_lowercase();
    let Some((stem, ext)) = name.rsplit_once('.') else { return false };
    matches!(ext, "webm" | "mp4" | "mov" | "ogv")
        && !["init", "chunk", "segment", "seg", "frag"].iter().any(|prefix| {
            stem.strip_prefix(prefix).is_some_and(|tail| !tail.starts_with(|c: char| c.is_ascii_alphabetic()))
        })
}

fn candidate(request: &Request, response: &Response) -> Option<(String, &'static str)> {
    if !(200..300).contains(&response.status()) { return None }
    let url = CefString::from(&request.url()).to_string();
    if !web(&url) || CefString::from(&request.method()).to_string() != "GET" { return None }
    let path = url.split(['?', '#']).next()?;
    let ext = path.rsplit('.').next()?.to_ascii_lowercase();
    let mime = CefString::from(&response.mime_type()).to_string().to_ascii_lowercase();
    let kind = match mime.as_str() {
        "application/vnd.apple.mpegurl" | "application/x-mpegurl" | "audio/mpegurl" | "audio/x-mpegurl" => "hls",
        "application/dash+xml" => "dash",
        _ if ext == "m3u8" => "hls",
        _ if ext == "mpd" => "dash",
        _ if request.resource_type() == ResourceType::MEDIA
            && !matches!(ext.as_str(), "m4s" | "ts" | "m4a" | "cmfv" | "cmfa")
            && (mime.starts_with("video/") && mime != "video/mp2t" || matches!(ext.as_str(), "mp4" | "webm" | "mov" | "ogv")) => "video",
        _ if request.resource_type() == ResourceType::XHR && mime.starts_with("video/")
            && mime != "video/mp2t" && media_file(path) => "file",
        _ => return None,
    };
    Some((url, kind))
}

impl Capture {
    pub fn filter(&self, request: &Request, response: &Response) -> Option<ResponseFilter> {
        let (url, kind) = candidate(request, response)?;
        // A seek can cancel a successful media range before completion.
        if kind == "video" {
            self.record(url, kind, playlist::Links::default());
            return None;
        }
        let pending = self.pending.get_or_init(|| Pending {
            kind, url, hls: (kind == "hls").then(playlist::Body::default),
        });
        pending.hls.as_ref().map(playlist::Body::filter)
    }

    pub fn complete(&self) {
        let Some(Pending { kind, url, hls }) = self.pending.get() else { return };
        let links = hls.as_ref().map(|body| body.links(url)).unwrap_or_default();
        self.record(url.clone(), kind, links);
    }

    fn record(&self, url: String, kind: &'static str, links: playlist::Links) {
        let Some(target) = self.evidence.upgrade() else { return };
        let Ok(mut evidence) = target.lock() else { return };
        evidence.link(links);
        evidence.record(url, kind);
    }
}

impl Evidence {
    // Looping and resuming both emit playing again, even after a history change.
    fn first_location(&mut self, blob: &str, location: Option<String>) -> Option<String> {
        if let Some(first) = self.blob_locations.get(blob) { return first.clone() }
        if self.blob_locations.len() == MAX_ITEMS { return None }
        self.blob_locations.insert(blob.to_owned(), location.clone());
        location
    }

    fn link(&mut self, links: playlist::Links) {
        for variant in links.variants {
            if self.links.variants.len() == playlist::MAX_LINKS { break }
            if self.sources.get(&variant) == Some(&"hls") {
                self.sources.remove(&variant);
            }
            self.links.variants.insert(variant);
        }
        self.links.incomplete |= links.incomplete;
        for segment in links.segments {
            self.files.remove(&segment);
            self.links.segment(segment);
        }
        if self.links.incomplete { self.files.clear(); }
    }

    fn record(&mut self, url: String, kind: &'static str) {
        if kind == "file" {
            if self.links.incomplete { return }
            if self.files.len() < MAX_FILES && !self.sources.contains_key(&url) && !self.links.segments.contains(&url) {
                self.files.insert(url);
            }
            return;
        }
        self.files.remove(&url);
        if kind == "hls" && self.links.variants.contains(&url) { return }
        if self.sources.len() == MAX_ITEMS && !self.sources.contains_key(&url) {
            self.overflow = true;
            return;
        }
        self.sources.insert(url, kind);
    }
}
