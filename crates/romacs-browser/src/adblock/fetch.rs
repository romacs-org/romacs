//! Filter list fetcher (`file://` and `curl` conditional GETs) and coalesced
//! background refresh worker for [`super::BlockerState`].

use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::thread::{self, JoinHandle};
use std::time::Duration;

use adblock::Engine;
use arc_swap::ArcSwap;

use super::cache::{
    atomic_write, list_filename, load_cached, load_list, load_resources_text, save_cached,
    save_list, sha256_hex, unix_now,
};
use super::{
    BlockerConfig, BlockerState, ConfigureParams, EngineMeta, ListMeta, ListSpec, build_engine,
    count_list_rules, host_of_url, is_trusted_url, normalize_sites,
};

static FETCH_SEQ: AtomicU64 = AtomicU64::new(0);

/// Seconds from a failed refresh to its first retry.
const FIRST_RETRY_SECS: u64 = 600;

/// Callback invoked when a refresh finishes (or fails).
pub type Waiter = Box<dyn FnOnce(Result<(), String>) + Send>;

/// Callback invoked whenever a background refresh publishes a new engine.
pub type OnPublish = Arc<dyn Fn() + Send + Sync>;

struct WorkerState {
    config: BlockerConfig,
    refresh_needed: bool,
    /// Set while the last refresh missed a list or failed.
    retry: Option<Retry>,
    stop: bool,
    waiters: Vec<Waiter>,
}

/// Serializes `ArcSwap<BlockerState>` publication between `configure` and
/// `run_refresh` (never acquired on `TID_IO` reads).
struct PublishState {
    config_epoch: u64,
    enabled: bool,
    disabled_sites: HashSet<String>,
}

/// Shared ad-blocker handle owning the lock-free state and background worker.
pub struct Blocker {
    state: Arc<ArcSwap<BlockerState>>,
    updating: Arc<AtomicBool>,
    stop_flag: Arc<AtomicBool>,
    publish: Arc<Mutex<PublishState>>,
    worker: Arc<(Mutex<WorkerState>, Condvar)>,
    thread: Option<JoinHandle<()>>,
}

impl Default for Blocker {
    fn default() -> Self {
        Self::new()
    }
}

impl Blocker {
    /// Start a new blocker, loading any cached `engine.dat` synchronously from
    /// the default cache directory without blocking on the network.
    #[must_use]
    pub fn new() -> Self {
        Self::create(None)
    }

    /// Start a new blocker that calls `on_publish` after each background refresh
    /// publishes a newly compiled engine.
    #[must_use]
    pub fn with_on_publish(on_publish: OnPublish) -> Self {
        Self::create(Some(on_publish))
    }

    fn create(on_publish: Option<OnPublish>) -> Self {
        let config = BlockerConfig::default();
        let initial = match load_cached(&config.cache_dir, config.resources_path.as_deref()) {
            Ok(Some((engine, meta))) => BlockerState {
                engine: Arc::new(engine),
                enabled: config.enabled,
                disabled_sites: config.disabled_sites.clone(),
                generation: 1,
                meta,
            },
            _ => BlockerState::default(),
        };
        let publish = Arc::new(Mutex::new(PublishState {
            config_epoch: 0,
            enabled: config.enabled,
            disabled_sites: config.disabled_sites.clone(),
        }));
        let state = Arc::new(ArcSwap::from_pointee(initial));
        let updating = Arc::new(AtomicBool::new(false));
        let stop_flag = Arc::new(AtomicBool::new(false));
        let worker = Arc::new((
            Mutex::new(WorkerState {
                config,
                refresh_needed: false,
                retry: None,
                stop: false,
                waiters: Vec::new(),
            }),
            Condvar::new(),
        ));
        let thread = spawn_worker(&state, &updating, &stop_flag, &publish, &worker, on_publish);
        Self { state, updating, stop_flag, publish, worker, thread }
    }

    /// Lock-free handle to the current [`BlockerState`].
    #[must_use]
    pub fn state(&self) -> Arc<ArcSwap<BlockerState>> {
        Arc::clone(&self.state)
    }

    /// Whether a background refresh is currently queued or in progress.
    #[must_use]
    pub fn is_updating(&self) -> bool {
        self.updating.load(Ordering::Acquire)
    }

    /// Apply a partial configuration update from `Romacs.adblock.configure`.
    ///
    /// # Errors
    /// Returns an error if inline rule compilation or resource loading fails.
    pub fn configure(&self, params: &ConfigureParams) -> Result<(), String> {
        let has_inline = params.rules_text.is_some() || params.trusted_rules_text.is_some();
        let empty_lists = params.lists.as_ref().is_some_and(Vec::is_empty);
        let (config, lists_changed, cache_changed, epoch) =
            self.update_config(params, has_inline || empty_lists);
        if has_inline {
            return self.apply_inline_rules(
                &config,
                params.rules_text.as_deref(),
                params.trusted_rules_text.as_deref(),
                epoch,
            );
        }
        if empty_lists {
            self.publish_engine(epoch, Engine::default(), EngineMeta { ready: true, ..EngineMeta::default() });
            return Ok(());
        }
        let need_cache = cache_changed || !self.state.load().meta.ready;
        let cached = if need_cache {
            load_cached(&config.cache_dir, config.resources_path.as_deref()).ok().flatten()
        } else {
            None
        };
        if let Some((engine, meta)) = cached {
            self.publish_engine(epoch, engine, meta);
        } else {
            self.publish_policy();
        }
        let latest = self.state.load();
        if !config.lists.is_empty() && should_refresh(&config, &latest.meta, lists_changed) {
            self.trigger_refresh(None);
        }
        Ok(())
    }

    /// Queue a background refresh; optional `waiter` runs when that refresh ends.
    pub fn trigger_refresh(&self, waiter: Option<Waiter>) {
        let (lock, cv) = &*self.worker;
        let mut guard = lock.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        guard.refresh_needed = true;
        self.updating.store(true, Ordering::Release);
        if let Some(w) = waiter {
            guard.waiters.push(w);
        }
        cv.notify_one();
    }

    fn update_config(
        &self,
        params: &ConfigureParams,
        force_bump: bool,
    ) -> (BlockerConfig, bool, bool, u64) {
        let (lock, cv) = &*self.worker;
        let mut guard = lock.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let mut lists_changed = false;
        let mut cache_changed = false;
        if let Some(enabled) = params.enabled {
            guard.config.enabled = enabled;
        }
        if let Some(entries) = &params.lists {
            let specs: Vec<ListSpec> =
                entries.iter().cloned().map(super::ListEntry::into_spec).collect();
            lists_changed = specs != guard.config.lists;
            guard.config.lists = specs;
        }
        if let Some(sites) = &params.disabled_sites {
            guard.config.disabled_sites = normalize_sites(sites);
        }
        if let Some(dir) = &params.cache_dir {
            cache_changed = dir != &guard.config.cache_dir;
            guard.config.cache_dir.clone_from(dir);
        }
        if let Some(res) = &params.resources_path {
            guard.config.resources_path = Some(res.clone());
        }
        if let Some(secs) = params.refresh_seconds {
            guard.config.refresh_seconds = secs;
        }
        let mut pub_guard = self.publish.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if force_bump || lists_changed || cache_changed {
            pub_guard.config_epoch = pub_guard.config_epoch.saturating_add(1);
        }
        pub_guard.enabled = guard.config.enabled;
        pub_guard.disabled_sites.clone_from(&guard.config.disabled_sites);
        let epoch = pub_guard.config_epoch;
        drop(pub_guard);
        let config = guard.config.clone();
        cv.notify_one();
        (config, lists_changed, cache_changed, epoch)
    }

    fn apply_inline_rules(
        &self,
        config: &BlockerConfig,
        untrusted: Option<&str>,
        trusted: Option<&str>,
        epoch: u64,
    ) -> Result<(), String> {
        let resources = load_resources_text(&config.cache_dir, config.resources_path.as_deref())?;
        let mut inputs: Vec<(&str, bool)> = Vec::new();
        if let Some(text) = untrusted {
            inputs.push((text, false));
        }
        if let Some(text) = trusted {
            inputs.push((text, true));
        }
        let (engine, network_rules, cosmetic_rules, resource_count) =
            build_engine(&inputs, resources.as_deref())?;
        let meta = EngineMeta {
            lists: Vec::new(),
            network_rules,
            cosmetic_rules,
            resources: resource_count,
            last_updated: unix_now(),
            engine_sha256: None,
            error: None,
            ready: true,
        };
        self.publish_engine(epoch, engine, meta);
        Ok(())
    }

    fn publish_engine(&self, epoch: u64, engine: Engine, meta: EngineMeta) {
        let pub_guard = self.publish.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if pub_guard.config_epoch != epoch {
            return;
        }
        let next_gen = self.state.load().generation.saturating_add(1);
        self.state.store(Arc::new(BlockerState {
            engine: Arc::new(engine),
            enabled: pub_guard.enabled,
            disabled_sites: pub_guard.disabled_sites.clone(),
            generation: next_gen,
            meta,
        }));
    }

    fn publish_policy(&self) {
        let pub_guard = self.publish.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let current = self.state.load();
        if current.enabled != pub_guard.enabled || current.disabled_sites != pub_guard.disabled_sites {
            self.state.store(Arc::new(
                current.with_policy(pub_guard.enabled, pub_guard.disabled_sites.clone()),
            ));
        }
    }
}

impl Drop for Blocker {
    fn drop(&mut self) {
        self.stop_flag.store(true, Ordering::Release);
        let (lock, cv) = &*self.worker;
        {
            let mut guard = lock.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            guard.stop = true;
            cv.notify_all();
        }
        if let Some(handle) = self.thread.take() {
            let _ = handle.join();
        }
    }
}

fn spawn_worker(
    state: &Arc<ArcSwap<BlockerState>>,
    updating: &Arc<AtomicBool>,
    stop_flag: &Arc<AtomicBool>,
    publish: &Arc<Mutex<PublishState>>,
    worker: &Arc<(Mutex<WorkerState>, Condvar)>,
    on_publish: Option<OnPublish>,
) -> Option<JoinHandle<()>> {
    let state_bg = Arc::clone(state);
    let updating_bg = Arc::clone(updating);
    let stop_bg = Arc::clone(stop_flag);
    let publish_bg = Arc::clone(publish);
    let worker_bg = Arc::clone(worker);
    thread::Builder::new()
        .name("romacs-adblock".into())
        .spawn(move || {
            worker_loop(&state_bg, &updating_bg, &stop_bg, &publish_bg, &worker_bg, on_publish.as_deref());
        })
        .ok()
}

fn should_refresh(config: &BlockerConfig, meta: &EngineMeta, lists_changed: bool) -> bool {
    if !meta.ready || lists_changed {
        return true;
    }
    let cached_urls: Vec<&str> = meta.lists.iter().map(|m| m.url.as_str()).collect();
    let wanted_urls: Vec<&str> = config.lists.iter().map(|s| s.url.as_str()).collect();
    if cached_urls != wanted_urls {
        return true;
    }
    config.refresh_seconds > 0
        && unix_now().saturating_sub(meta.last_updated) >= config.refresh_seconds
}

fn worker_loop(
    state: &ArcSwap<BlockerState>,
    updating: &AtomicBool,
    stop: &AtomicBool,
    publish: &Mutex<PublishState>,
    worker: &(Mutex<WorkerState>, Condvar),
    on_publish: Option<&(dyn Fn() + Send + Sync)>,
) {
    let (lock, cv) = worker;
    loop {
        let Some((config, waiters, epoch)) = wait_for_job(state, updating, publish, lock, cv) else {
            return;
        };
        let result = run_refresh(state, &config, stop, publish, epoch);
        {
            let mut guard = lock.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            let missed = result.as_ref().map_or(true, |refresh| refresh.missed);
            guard.retry = missed.then(|| Retry::after(guard.retry, unix_now(), guard.config.refresh_seconds));
            if !guard.refresh_needed {
                updating.store(false, Ordering::Release);
            }
        }
        if result.as_ref().is_ok_and(|refresh| refresh.published)
            && let Some(notify) = on_publish
        {
            notify();
        }
        let waiter_result = result.map(|_| ());
        for waiter in waiters {
            waiter(waiter_result.clone());
        }
    }
}

fn wait_for_job(
    state: &ArcSwap<BlockerState>,
    updating: &AtomicBool,
    publish: &Mutex<PublishState>,
    lock: &Mutex<WorkerState>,
    cv: &Condvar,
) -> Option<(BlockerConfig, Vec<Waiter>, u64)> {
    let mut guard = lock.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    while !guard.stop && !guard.refresh_needed {
        let wait = next_periodic_wait(&guard.config, unix_now(), state.load().meta.last_updated, guard.retry);
        match wait {
            Some(dur) => {
                let (next, res) = cv
                    .wait_timeout(guard, dur)
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                guard = next;
                if res.timed_out() && !guard.config.lists.is_empty() {
                    guard.refresh_needed = true;
                }
            }
            None => {
                guard = cv.wait(guard).unwrap_or_else(std::sync::PoisonError::into_inner);
            }
        }
    }
    if guard.stop {
        updating.store(false, Ordering::Release);
        let pending = std::mem::take(&mut guard.waiters);
        drop(guard);
        for waiter in pending {
            waiter(Err("blocker shutting down".into()));
        }
        return None;
    }
    guard.refresh_needed = false;
    updating.store(true, Ordering::Release);
    let epoch = publish.lock().unwrap_or_else(std::sync::PoisonError::into_inner).config_epoch;
    Some((guard.config.clone(), std::mem::take(&mut guard.waiters), epoch))
}

/// When a refresh failed, and the seconds from then to its retry.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Retry {
    at: u64,
    wait: u64,
}

impl Retry {
    /// The retry of a refresh that failed at NOW, PREVIOUS that of the
    /// failure right before it: twice as late each time, so a list that is
    /// gone for good costs no more than the refreshes every `REFRESH_SECONDS`.
    fn after(previous: Option<Self>, now: u64, refresh_seconds: u64) -> Self {
        let wait = previous.map_or(FIRST_RETRY_SECS, |retry| retry.wait.saturating_mul(2));
        Self { at: now, wait: wait.min(refresh_seconds.max(FIRST_RETRY_SECS)) }
    }
}

/// How long the worker sleeps from NOW to the next refresh by itself: the
/// failed one's RETRY, else the interval since `LAST_UPDATED`.
fn next_periodic_wait(config: &BlockerConfig, now: u64, last_updated: u64, retry: Option<Retry>) -> Option<Duration> {
    if config.lists.is_empty() || config.refresh_seconds == 0 {
        return None;
    }
    let (anchor, interval) = retry.map_or((last_updated, config.refresh_seconds), |retry| (retry.at, retry.wait));
    let remaining = interval.saturating_sub(now.saturating_sub(anchor)).max(1);
    Some(Duration::from_secs(remaining))
}

/// What a refresh that built an engine did.
struct Refresh {
    /// The engine is the blocker's: no newer configuration came meanwhile.
    published: bool,
    /// A list could not be fetched; `EngineMeta::error` says why.
    missed: bool,
}

fn run_refresh(
    state: &ArcSwap<BlockerState>,
    config: &BlockerConfig,
    stop: &AtomicBool,
    publish: &Mutex<PublishState>,
    epoch: u64,
) -> Result<Refresh, String> {
    let prev = state.load();
    let prev_lists: HashMap<&str, &ListMeta> =
        prev.meta.lists.iter().map(|m| (m.url.as_str(), m)).collect();
    let Fetched { texts, metas, missed } = fetch_all_lists(&config.lists, &config.cache_dir, &prev_lists, stop)
        .inspect_err(|err| record_error(state, publish, epoch, err.clone()))?;
    let resources = load_resources_text(&config.cache_dir, config.resources_path.as_deref())
        .inspect_err(|err| record_error(state, publish, epoch, err.clone()))?;
    let inputs: Vec<(&str, bool)> = texts.iter().map(|(t, tr)| (t.as_str(), *tr)).collect();
    let (engine, network_rules, cosmetic_rules, resource_count) =
        build_engine(&inputs, resources.as_deref())
            .inspect_err(|err| record_error(state, publish, epoch, err.clone()))?;
    let mut meta = EngineMeta {
        lists: metas,
        network_rules,
        cosmetic_rules,
        resources: resource_count,
        last_updated: unix_now(),
        engine_sha256: None,
        error: missed.clone(),
        ready: true,
    };
    let published = publish_built_engine(state, publish, epoch, &config.cache_dir, engine, &mut meta);
    Ok(Refresh { published, missed: missed.is_some() })
}

fn publish_built_engine(
    state: &ArcSwap<BlockerState>,
    publish: &Mutex<PublishState>,
    epoch: u64,
    cache_dir: &Path,
    engine: Engine,
    meta: &mut EngineMeta,
) -> bool {
    let pub_guard = publish.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    if pub_guard.config_epoch != epoch {
        return false;
    }
    if let Err(err) = save_cached(cache_dir, &engine, meta) {
        meta.error = Some(err);
    }
    let next_gen = state.load().generation.saturating_add(1);
    state.store(Arc::new(BlockerState {
        engine: Arc::new(engine),
        enabled: pub_guard.enabled,
        disabled_sites: pub_guard.disabled_sites.clone(),
        generation: next_gen,
        meta: meta.clone(),
    }));
    true
}

fn record_error(
    state: &ArcSwap<BlockerState>,
    publish: &Mutex<PublishState>,
    epoch: u64,
    err: String,
) {
    let pub_guard = publish.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    if pub_guard.config_epoch != epoch {
        return;
    }
    let current = state.load();
    let mut meta = current.meta.clone();
    meta.error = Some(err);
    state.store(Arc::new(BlockerState {
        engine: Arc::clone(&current.engine),
        enabled: pub_guard.enabled,
        disabled_sites: pub_guard.disabled_sites.clone(),
        generation: current.generation,
        meta,
    }));
}

/// The lists of one refresh.
#[derive(Default)]
struct Fetched {
    /// Each list's text, and whether it is trusted.
    texts: Vec<(String, bool)>,
    metas: Vec<ListMeta>,
    /// Why the first list that could not be fetched was not.
    missed: Option<String>,
}

/// Fetch the lists of SPECS. One that fails gives the body its last fetch
/// left (PREV its metadata) or, without one, is left out.
///
/// # Errors
/// No list could be fetched, or the blocker shuts down.
fn fetch_all_lists(
    specs: &[ListSpec],
    cache_dir: &Path,
    prev: &HashMap<&str, &ListMeta>,
    stop: &AtomicBool,
) -> Result<Fetched, String> {
    let (mut fetched, mut fresh) = (Fetched::default(), false);
    for spec in specs {
        let prev = prev.get(spec.url.as_str()).copied();
        let list = fetch_one_list(spec, cache_dir, prev, stop);
        if stop.load(Ordering::Acquire) {
            return Err("blocker shutting down".into());
        }
        fresh |= list.is_ok();
        let list = match list {
            Ok(list) => Some(list),
            Err(err) => {
                fetched.missed.get_or_insert(err);
                prev.and_then(|meta| cached_list(spec, cache_dir, meta))
            }
        };
        if let Some((text, meta)) = list {
            fetched.texts.push((text, meta.trusted));
            fetched.metas.push(meta);
        }
    }
    match fetched.missed {
        Some(err) if !fresh => Err(err),
        _ => Ok(fetched),
    }
}

/// The body SPEC's last fetch left, META its metadata, if it is intact. It
/// is trusted as it was then: where the list redirects to is not known now.
fn cached_list(spec: &ListSpec, cache_dir: &Path, meta: &ListMeta) -> Option<(String, ListMeta)> {
    if !cached_body_matches(cache_dir, &meta.filename, Some(meta)) {
        return None;
    }
    let trusted = spec.trusted.unwrap_or(meta.trusted && is_trusted_url(&spec.url));
    Some((load_list(cache_dir, &meta.filename).ok()?, ListMeta { trusted, ..meta.clone() }))
}

/// Validate that a remote list URL uses `http://` or `https://` with no leading option flag.
///
/// # Errors
/// Returns an error if `url` starts with `-`, contains control/whitespace characters,
/// or is not an `http://` or `https://` URL with a non-empty host.
pub fn validate_http_url(url: &str) -> Result<(), String> {
    if url.starts_with('-') || url.chars().any(char::is_control) || url.chars().any(char::is_whitespace) {
        return Err(format!("invalid list URL: {url}"));
    }
    if !url.starts_with("https://") && !url.starts_with("http://") {
        return Err(format!("unsupported list URL scheme: {url}"));
    }
    if host_of_url(url).is_none() {
        return Err(format!("missing host in list URL: {url}"));
    }
    Ok(())
}

/// Effective trust for `spec` after following redirects to `effective_url`.
///
/// Automatic trust requires BOTH the requested URL and the post-redirect
/// effective URL to be HTTPS under the trusted uBlock Origin prefixes.
#[must_use]
pub fn effective_list_trust(spec: &ListSpec, effective_url: &str) -> bool {
    match spec.trusted {
        Some(flag) => flag,
        None => is_trusted_url(&spec.url) && is_trusted_url(effective_url),
    }
}

fn fetch_one_list(
    spec: &ListSpec,
    cache_dir: &Path,
    prev: Option<&ListMeta>,
    stop: &AtomicBool,
) -> Result<(String, ListMeta), String> {
    let filename = list_filename(&spec.url);
    let (text, etag, last_modified, trusted) = if let Some(path) = file_url_path(&spec.url) {
        let text = fs::read_to_string(&path)
            .map_err(|err| format!("read {}: {err}", path.display()))?;
        let _ = save_list(cache_dir, &filename, &text);
        (text, None, None, spec.trusted.unwrap_or(false))
    } else {
        fetch_http(spec, cache_dir, &filename, prev, stop)?
    };
    let body_sha256 = Some(sha256_hex(text.as_bytes()));
    let (network_rules, cosmetic_rules) = count_list_rules(&text, trusted);
    let meta = ListMeta {
        url: spec.url.clone(),
        filename,
        etag,
        last_modified,
        body_sha256,
        network_rules,
        cosmetic_rules,
        trusted,
    };
    Ok((text, meta))
}

fn file_url_path(url: &str) -> Option<PathBuf> {
    let rest = url.strip_prefix("file://")?;
    Some(PathBuf::from(rest))
}

fn cached_body_matches(cache_dir: &Path, filename: &str, prev: Option<&ListMeta>) -> bool {
    let Some(expected) = prev.and_then(|m| m.body_sha256.as_deref()) else {
        return false;
    };
    fs::read(cache_dir.join("lists").join(filename))
        .is_ok_and(|bytes| sha256_hex(&bytes) == expected)
}

fn fetch_http(
    spec: &ListSpec,
    cache_dir: &Path,
    filename: &str,
    prev: Option<&ListMeta>,
    stop: &AtomicBool,
) -> Result<(String, Option<String>, Option<String>, bool), String> {
    validate_http_url(&spec.url)?;
    let valid_cache = cached_body_matches(cache_dir, filename, prev);
    let seq = FETCH_SEQ.fetch_add(1, Ordering::Relaxed);
    let pid = std::process::id();
    let tmp_dir = cache_dir.join("lists");
    fs::create_dir_all(&tmp_dir).map_err(|err| format!("mkdir {}: {err}", tmp_dir.display()))?;
    let hdr_path = tmp_dir.join(format!(".hdr.{pid}.{seq}"));
    let body_path = tmp_dir.join(format!(".body.{pid}.{seq}"));
    let mut cmd = build_curl_command(&spec.url, &hdr_path, &body_path, valid_cache.then_some(prev).flatten());
    let output = run_cancellable(&mut cmd, stop);
    let result = finish_http(spec, cache_dir, filename, prev, &hdr_path, &body_path, output);
    let _ = fs::remove_file(&hdr_path);
    let _ = fs::remove_file(&body_path);
    result
}

fn build_curl_command(
    url: &str,
    hdr_path: &Path,
    body_path: &Path,
    prev: Option<&ListMeta>,
) -> Command {
    let mut cmd = Command::new("curl");
    cmd.args([
        "-q",
        "--proto", "=http,https",
        "--proto-redir", "=http,https",
        "--fail", "--location", "--silent", "--show-error",
        "--max-time", "60",
        "--write-out", "%{http_code}\n%{url_effective}",
    ])
    .arg("--dump-header").arg(hdr_path)
    .arg("--output").arg(body_path)
    .stdout(std::process::Stdio::piped())
    .stderr(std::process::Stdio::piped());
    if let Some(meta) = prev {
        if let Some(etag) = meta.etag.as_deref() {
            cmd.args(["-H", &format!("If-None-Match: {etag}")]);
        }
        if let Some(lm) = meta.last_modified.as_deref() {
            cmd.args(["-H", &format!("If-Modified-Since: {lm}")]);
        }
    }
    cmd.args(["--url", url]);
    cmd
}

fn run_cancellable(cmd: &mut Command, stop: &AtomicBool) -> std::io::Result<std::process::Output> {
    let mut child = cmd.spawn()?;
    loop {
        if let Some(_status) = child.try_wait()? {
            return child.wait_with_output();
        }
        if stop.load(Ordering::Acquire) {
            let _ = child.kill();
            let _ = child.wait();
            return Err(std::io::Error::new(std::io::ErrorKind::Interrupted, "shutting down"));
        }
        thread::sleep(Duration::from_millis(50));
    }
}

fn finish_http(
    spec: &ListSpec,
    cache_dir: &Path,
    filename: &str,
    prev: Option<&ListMeta>,
    hdr_path: &Path,
    body_path: &Path,
    output: std::io::Result<std::process::Output>,
) -> Result<(String, Option<String>, Option<String>, bool), String> {
    let url = &spec.url;
    let output = output.map_err(|err| format!("curl {url}: {err}"))?;
    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr).trim().to_owned();
        return Err(format!("fetch {url}: {stderr}"));
    }
    let stdout = String::from_utf8_lossy(&output.stdout);
    let mut lines = stdout.lines();
    let code = lines.next().unwrap_or_default().trim();
    let effective_url = lines.next().unwrap_or(url).trim();
    let trusted = effective_list_trust(spec, effective_url);
    let headers = fs::read_to_string(hdr_path).unwrap_or_default();
    let (etag, last_modified) = parse_response_headers(&headers);
    if code == "304" {
        let text = load_list(cache_dir, filename)?;
        return Ok((
            text,
            etag.or_else(|| prev.and_then(|m| m.etag.clone())),
            last_modified.or_else(|| prev.and_then(|m| m.last_modified.clone())),
            trusted,
        ));
    }
    let text = fs::read_to_string(body_path)
        .map_err(|err| format!("read response for {url}: {err}"))?;
    let _ = atomic_write(&cache_dir.join("lists").join(filename), text.as_bytes());
    Ok((text, etag, last_modified, trusted))
}

/// Extract `ETag` and `Last-Modified` from the final HTTP header block.
fn parse_response_headers(raw: &str) -> (Option<String>, Option<String>) {
    let mut etag = None;
    let mut last_modified = None;
    for line in raw.lines() {
        let trimmed = line.trim();
        if trimmed.starts_with("HTTP/") {
            etag = None;
            last_modified = None;
            continue;
        }
        if let Some((name, value)) = trimmed.split_once(':') {
            if name.eq_ignore_ascii_case("etag") {
                etag = Some(value.trim().to_owned());
            } else if name.eq_ignore_ascii_case("last-modified") {
                last_modified = Some(value.trim().to_owned());
            }
        }
    }
    (etag, last_modified)
}

#[cfg(test)]
mod tests {
    use std::sync::mpsc;

    use super::*;
    use crate::adblock::{DEFAULT_REFRESH_SECONDS, ListEntry};

    #[test]
    fn file_url_refresh_and_hot_swap() {
        let dir = std::env::temp_dir().join(format!("romacs-adblock-fetch-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).expect("dir");
        let list_path = dir.join("list.txt");
        fs::write(&list_path, "||first-ad.example^$script\n").expect("write v1");
        let list_url = format!("file://{}", list_path.display());

        let blocker = Blocker::new();
        blocker
            .configure(&ConfigureParams {
                enabled: Some(true),
                lists: Some(vec![ListEntry::Url(list_url)]),
                cache_dir: Some(dir.join("cache")),
                refresh_seconds: Some(0),
                ..ConfigureParams::default()
            })
            .expect("configure");
        let (tx, rx) = mpsc::channel();
        blocker.trigger_refresh(Some(Box::new(move |res| {
            let _ = tx.send(res);
        })));
        rx.recv_timeout(Duration::from_secs(10)).expect("refresh v1").expect("ok v1");
        assert!(blocker.state().load().check_network("https://first-ad.example/a.js", "https://site.test/", "script", "GET", "site.test"));
        assert!(!blocker.state().load().check_network("https://second-ad.example/b.js", "https://site.test/", "script", "GET", "site.test"));

        fs::write(&list_path, "||first-ad.example^$script\n||second-ad.example^$script\n").expect("write v2");
        let (tx2, rx2) = mpsc::channel();
        blocker.trigger_refresh(Some(Box::new(move |res| {
            let _ = tx2.send(res);
        })));
        rx2.recv_timeout(Duration::from_secs(10)).expect("refresh v2").expect("ok v2");
        assert!(blocker.state().load().check_network("https://second-ad.example/b.js", "https://site.test/", "script", "GET", "site.test"));
        drop(blocker);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn policy_toggle_survives_refresh_and_stale_build_is_discarded() {
        let dir = std::env::temp_dir().join(format!("romacs-adblock-b3-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).expect("dir");
        let state = ArcSwap::from_pointee(BlockerState::default());
        let publish = Mutex::new(PublishState {
            config_epoch: 1,
            enabled: true,
            disabled_sites: normalize_sites(&["exempt.example".into()]),
        });
        let (engine, net, _, _) = build_engine(&[("||ad.example^$script\n", false)], None).expect("engine");
        let mut meta = EngineMeta { network_rules: net, ready: true, ..EngineMeta::default() };
        // Publish for matching epoch pairs engine with current disabled_sites.
        publish_built_engine(&state, &publish, 1, &dir, engine, &mut meta);
        let loaded = state.load();
        assert!(loaded.disabled_sites.contains("exempt.example"));
        assert!(loaded.check_network("https://ad.example/x.js", "https://other.example/", "script", "GET", "other.example"));
        assert!(!loaded.check_network("https://ad.example/x.js", "https://exempt.example/", "script", "GET", "exempt.example"));

        // Bump epoch (simulating configure changing lists/inline rules while old refresh built).
        publish.lock().expect("lock").config_epoch = 2;
        let (stale_engine, _, _, _) = build_engine(&[("||stale.example^$script\n", false)], None).expect("stale");
        let mut stale_meta = EngineMeta { network_rules: 1, ready: true, ..EngineMeta::default() };
        publish_built_engine(&state, &publish, 1, &dir, stale_engine, &mut stale_meta);
        assert!(!state.load().check_network("https://stale.example/x.js", "https://other.example/", "script", "GET", "other.example"));
        assert!(state.load().check_network("https://ad.example/x.js", "https://other.example/", "script", "GET", "other.example"));
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn empty_lists_clears_active_engine() {
        let dir = std::env::temp_dir().join(format!("romacs-adblock-empty-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).expect("dir");
        let blocker = Blocker::new();
        blocker
            .configure(&ConfigureParams {
                enabled: Some(true),
                cache_dir: Some(dir.join("cache")),
                rules_text: Some("||ad.example^$script\n".into()),
                ..ConfigureParams::default()
            })
            .expect("inline");
        assert!(blocker.state().load().check_network("https://ad.example/x.js", "https://site.test/", "script", "GET", "site.test"));
        blocker
            .configure(&ConfigureParams {
                lists: Some(Vec::new()),
                ..ConfigureParams::default()
            })
            .expect("clear");
        assert!(!blocker.state().load().check_network("https://ad.example/x.js", "https://site.test/", "script", "GET", "site.test"));
        drop(blocker);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn validates_http_urls_and_post_redirect_trust() {
        assert!(validate_http_url("https://easylist.to/easylist/easylist.txt").is_ok());
        assert!(validate_http_url("http://127.0.0.1:8080/list.txt").is_ok());
        assert!(validate_http_url("-K /etc/passwd").is_err());
        assert!(validate_http_url("--config=/tmp/x").is_err());
        assert!(validate_http_url("file:///etc/passwd").is_err());
        assert!(validate_http_url("ftp://example.com/list.txt").is_err());
        assert!(validate_http_url("https://example.com/a\nb").is_err());

        let trusted_spec = ListSpec {
            url: "https://ublockorigin.github.io/uAssetsCDN/filters/quick-fixes.min.txt".into(),
            trusted: None,
        };
        assert!(effective_list_trust(&trusted_spec, "https://ublockorigin.github.io/uAssetsCDN/filters/quick-fixes.min.txt"));
        assert!(!effective_list_trust(&trusted_spec, "https://evil.example/quick-fixes.min.txt"));
        assert!(!effective_list_trust(&trusted_spec, "http://ublockorigin.github.io/uAssetsCDN/filters/quick-fixes.min.txt"));

        let untrusted_spec = ListSpec {
            url: "https://example.com/redirect".into(),
            trusted: None,
        };
        assert!(!effective_list_trust(&untrusted_spec, "https://ublockorigin.github.io/uAssetsCDN/filters/quick-fixes.min.txt"));
    }

    #[test]
    fn a_failed_refresh_is_retried_soon_then_ever_later() {
        let lists = vec![ListSpec { url: "https://example.com/a.txt".into(), trusted: None }];
        let config = BlockerConfig { lists, ..BlockerConfig::default() };
        let wait = |now, retry| next_periodic_wait(&config, now, 1000, retry).expect("a refresh is due").as_secs();
        let day = DEFAULT_REFRESH_SECONDS;
        assert_eq!(wait(1000, None), day);
        let first = Retry::after(None, 5000, day);
        assert_eq!((wait(5000, Some(first)), wait(5100, Some(first))), (600, 500));
        let second = Retry::after(Some(first), 5600, day);
        assert_eq!(wait(5600, Some(second)), 1200);
        let last = (0..20).fold(second, |retry, _| Retry::after(Some(retry), 9000, day));
        assert_eq!(wait(9000, Some(last)), day, "no later than a refresh");
        assert_eq!(Retry::after(None, 5000, 30).wait, 600, "nor sooner for a short interval");
    }

    /// A list that is gone takes no other list with it, and while its last
    /// body is there, not even its own rules.
    #[test]
    fn a_failed_list_leaves_the_others_and_its_last_body() {
        let dir = std::env::temp_dir().join(format!("romacs-adblock-missed-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).expect("dir");
        let list = |name: &str| ListSpec { url: format!("file://{}", dir.join(name).display()), trusted: None };
        let config = BlockerConfig { lists: vec![list("gone.txt"), list("here.txt")], cache_dir: dir.join("cache"), ..BlockerConfig::default() };
        let state = ArcSwap::from_pointee(BlockerState::default());
        let publish = Mutex::new(PublishState { config_epoch: 0, enabled: true, disabled_sites: HashSet::new() });
        let refresh = || run_refresh(&state, &config, &AtomicBool::new(false), &publish, 0).map(|refresh| (refresh.published, refresh.missed));
        let blocks = |host: &str| state.load().check_network(&format!("https://{host}/a.js"), "https://site.test/", "script", "GET", "site.test");

        assert!(refresh().is_err(), "neither list is there");
        fs::write(dir.join("here.txt"), "||here.example^$script\n").expect("write");
        assert_eq!(refresh(), Ok((true, true)));
        assert!(blocks("here.example"));
        assert!(state.load().meta.error.as_deref().is_some_and(|err| err.contains("gone.txt")));

        fs::write(dir.join("gone.txt"), "||gone.example^$script\n").expect("write");
        assert_eq!(refresh(), Ok((true, false)));
        assert_eq!(state.load().meta.error, None);
        fs::remove_file(dir.join("gone.txt")).expect("gone again");
        assert_eq!(refresh(), Ok((true, true)));
        assert!(blocks("gone.example") && blocks("here.example"));
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn parses_final_redirect_headers() {
        let raw = "HTTP/1.1 301 Moved\r\nETag: \"old\"\r\n\r\nHTTP/1.1 200 OK\r\nETag: \"new\"\r\nLast-Modified: Wed, 01 Jan 2026 00:00:00 GMT\r\n\r\n";
        let (etag, lm) = parse_response_headers(raw);
        assert_eq!(etag.as_deref(), Some("\"new\""));
        assert_eq!(lm.as_deref(), Some("Wed, 01 Jan 2026 00:00:00 GMT"));
    }
}
