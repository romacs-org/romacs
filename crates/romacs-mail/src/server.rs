//! Unix-socket NDJSON daemon (`romacs-mail serve`), client sessions and notifications.

use crate::db::eval::Clock;
use crate::db::fast_index::FastIndex;
use crate::db::name::refuse_gone;
use crate::db::schema::{expand_tilde, load_config, open_reader, open_writer_telling};
use crate::db::search::{clear_search_results, execute_count};
use crate::db::tags::{folders, tag_counts};
use crate::lock;
use crate::maildir::{resolve_sent_folder, write_sent_maildir_copy};
use crate::model::{
    AccountStatus, IndexStatus, MAX_LINE_BYTES, MailConfig, MailError, SearchReply, StatusPayload, SyncState,
};
use crate::net::{AccountConfig, send_message};
use crate::now_unix;
use crate::proto::{
    ReadLineResult, RpcRequest, format_arrived_event, format_error_line, format_event_line,
    format_result_line, make_hello, read_bounded_line,
};
use crate::query::parser::{Expr, parse_query};
use crate::sync::store::{CommitOutcome, SyncCommit};
use crate::sync::{SentFolder, SyncHost, SyncManager, dry_run_accounts};
use crossbeam_channel::{Receiver, Sender, TrySendError, bounded, unbounded};
pub use retire::lock_offline;
use retire::{Retirement, Session};
use search::{GivenUp, Searches, Slots};
use waiting::{Waiting, accept_failed};
use rusqlite::Connection;
use serde_json::{Value, json};
use std::cell::{Cell, RefCell};
use std::io::{BufReader, Write};
use std::os::unix::fs::DirBuilderExt;
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, RwLock, Weak};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

mod find;
mod identity;
mod parts;
mod rescan;
mod retire;
mod search;
pub(crate) mod unfinished;
mod waiting;
#[cfg(test)]
mod tests;
#[cfg(test)]
mod seen_tests;
#[cfg(test)]
mod unfinished_tests;
mod writer;

const TREE_PAYLOAD: usize = MAX_LINE_BYTES - 4096;
const STATUS_THROTTLE: Duration = Duration::from_millis(250);

/// Runtime paths for starting the daemon.
#[derive(Debug, Clone)]
pub struct ServerPaths {
    /// Path to `index.sqlite`.
    pub index_path: PathBuf,
    /// Path to `mail.sock`.
    pub socket_path: PathBuf,
    /// Directory for large bodies and extracted parts.
    pub tmp_dir: PathBuf,
}

/// Handle to a running server: serve until it retires, or stop it.
pub struct ServerHandle {
    accept_thread: JoinHandle<Vec<Session>>,
    writer_thread: JoinHandle<()>,
    shared: Arc<SharedState>,
    /// Held while this may write the index or send.
    lock: std::fs::File,
}

type Reply<T> = Sender<Result<T, MailError>>;
type Answer<T> = Receiver<Result<T, MailError>>;

enum WriteCmd {
    Configure {
        config: MailConfig,
        reply: Reply<()>,
    },
    MaterializeSearch(SearchCmd),
    DropSearch(i64),
    Tag(TagCmd),
    IndexSentFile {
        path: PathBuf,
        folder: String,
        reply: Reply<()>,
    },
    TriggerIndex,
    SyncCommit {
        commit: SyncCommit,
        reply: Reply<CommitOutcome>,
    },
    ApplySpamModel(Result<crate::spam::TrainedModel, MailError>),
    Shutdown,
}

struct SearchCmd {
    query: String,
    clock: Clock,
    replace: Option<i64>,
    limit: Option<usize>,
    given_up: GivenUp,
    reply: Reply<SearchReply>,
}

struct TagCmd {
    query: String,
    /// Only what a search shows: less the default exclusions.
    shown: bool,
    /// Which messages were shown, as a search says: none but those.
    seen: Option<String>,
    /// `query` is a `change`: none when what it names is gone.
    change: bool,
    add: Vec<String>,
    remove: Vec<String>,
    clock: Clock,
    reply: Reply<u64>,
}

struct SharedState {
    paths: ServerPaths,
    writer_tx: Sender<WriteCmd>,
    clients: Mutex<Vec<Sender<String>>>,
    config: Mutex<MailConfig>,
    /// Told only once `fast_index` has it: see `publish_index`.
    index_status: Mutex<IndexStatus>,
    last_status_emit: Mutex<Option<Instant>>,
    fast_index: RwLock<FastIndex>,
    /// No new clients.
    closing: AtomicBool,
    /// Nor any more commands for the writer.
    shutdown: AtomicBool,
    retirement: Retirement,
    spam_training: AtomicBool,
    index_queued: AtomicBool,
    sync: SyncManager,
    find: find::FindState,
}

// Every client and the writer keep the daemon alive. The account callbacks
// must not keep their own manager (and the entire index) alive after stop.
impl SyncHost for Weak<SharedState> {
    fn commit(&self, commit: SyncCommit) -> Result<CommitOutcome, MailError> {
        self.upgrade()
            .ok_or_else(writer_unavailable)?
            .write(|reply| WriteCmd::SyncCommit { commit, reply })
    }

    fn status_changed(&self) {
        if let Some(shared) = self.upgrade() {
            shared.emit_status(true);
        }
    }

    fn arrived(&self, account: &str, folder: &str, count: usize, threads: &[i64]) {
        if let Some(shared) = self.upgrade() {
            shared.broadcast(&format_arrived_event(account, folder, count, threads));
        }
    }
}

fn answer<T>(result: &Answer<T>) -> Result<T, MailError> {
    result.recv().map_err(|_| unfinished::error(""))?
}

fn writer_unavailable() -> MailError {
    MailError::Internal("writer thread unavailable".into())
}

impl SharedState {
    fn new(
        paths: ServerPaths,
        writer_tx: Sender<WriteCmd>,
        config: MailConfig,
        (messages, threads): (i64, i64),
        fast_index: FastIndex,
    ) -> Arc<Self> {
        Arc::new_cyclic(|host: &Weak<Self>| Self {
            sync: SyncManager::new(Arc::new(host.clone()), paths.index_path.clone()),
            paths,
            writer_tx,
            clients: Mutex::new(Vec::new()),
            config: Mutex::new(config),
            index_status: Mutex::new(IndexStatus { messages, threads, indexing: None }),
            last_status_emit: Mutex::new(None),
            fast_index: RwLock::new(fast_index),
            closing: AtomicBool::new(false),
            shutdown: AtomicBool::new(false),
            retirement: Retirement::new(),
            spam_training: AtomicBool::new(false),
            index_queued: AtomicBool::new(false),
            find: find::FindState::default(),
        })
    }

    fn write<T>(&self, command: impl FnOnce(Reply<T>) -> WriteCmd) -> Result<T, MailError> {
        answer(&self.queue(command)?)
    }

    /// Have the writer do `command` after all it has been given, without
    /// waiting for its `answer`.
    fn queue<T>(&self, command: impl FnOnce(Reply<T>) -> WriteCmd) -> Result<Answer<T>, MailError> {
        let (reply, result) = bounded(1);
        self.writer_tx
            .send(command(reply))
            .map_err(|_| writer_unavailable())?;
        Ok(result)
    }

    fn config(&self) -> MailConfig {
        lock::hold(&self.config).clone()
    }

    /// Queue at most one incremental local Maildir rescan pass on the writer thread.
    fn queue_index(&self) {
        if !self.index_queued.swap(true, Ordering::SeqCst) {
            let _ = self.writer_tx.send(WriteCmd::TriggerIndex);
        }
    }

    fn snapshot_status(&self) -> StatusPayload {
        let accounts = lock::hold(&self.config)
            .account_names()
            .into_iter()
            .map(|name| {
                self.sync.status(&name).unwrap_or(AccountStatus {
                    name,
                    state: SyncState::Idle,
                    error: None,
                    last: None,
                })
            })
            .collect();
        StatusPayload { accounts, index: self.index_status().clone() }
    }

    fn broadcast(&self, line: &str) {
        // Never drop a live client on a full event queue; drop the redundant event instead.
        lock::hold(&self.clients).retain(|tx| {
            !matches!(
                tx.try_send(line.to_owned()),
                Err(TrySendError::Disconnected(_))
            )
        });
    }

    fn emit_status(&self, force: bool) {
        let now = Instant::now();
        let mut last = lock::hold(&self.last_status_emit);
        let due = force || last.is_none_or(|t| now.duration_since(t) >= STATUS_THROTTLE);
        if due {
            *last = Some(now);
        }
        drop(last);
        if due {
            let payload = self.snapshot_status();
            if let Ok(val) = serde_json::to_value(payload) {
                self.broadcast(&format_event_line("status", &val));
            }
        }
    }

    fn emit_changed(&self, threads: &[i64]) {
        // Each signed identifier plus its comma fits in 21 bytes. Large
        // repairs invalidate every view instead of overflowing a frame.
        let mut batch = if threads.len() > (MAX_LINE_BYTES - 128) / 21 {
            Vec::new()
        } else {
            threads.to_vec()
        };
        batch.sort_unstable();
        batch.dedup();
        self.broadcast(&format_event_line("changed", &json!({ "threads": batch })));
    }

    /// Tell clients that `op`, which none of them waits for, failed.
    fn emit_failed(&self, op: &str, why: &str) {
        self.broadcast(&format_event_line("error", &json!({ "op": op, "message": why })));
    }
}

/// Start the daemon in background threads (returns `None` if an existing daemon already answers).
///
/// # Errors
/// Returns `MailError::Io` or `MailError::Db` if binding or DB setup fails.
pub fn start_server(paths: ServerPaths) -> Result<Option<ServerHandle>, MailError> {
    start_server_with_rescan(paths, rescan::LOCAL_RESCAN_INTERVAL)
}

/// Start the daemon with a custom local Maildir rescan interval.
///
/// # Errors
/// Returns `MailError::Io` or `MailError::Db` if binding or DB setup fails.
pub fn start_server_with_rescan(
    paths: ServerPaths,
    rescan_interval: Duration,
) -> Result<Option<ServerHandle>, MailError> {
    let Some(lock) = retire::become_the_daemon(&paths.index_path, &paths.socket_path)? else {
        return Ok(None);
    };
    ensure_socket_dir(&paths.socket_path)?;
    if paths.socket_path.exists() {
        let _ = std::fs::remove_file(&paths.socket_path);
    }
    let waiting = Waiting::open(&paths.socket_path)?;
    let (conn, initial_cfg, fast_index, counts) = match open_index(&paths.index_path, || waiting.say_upgrading()) {
        Ok(index) => index,
        Err(err) => {
            waiting.fail(&err);
            return Err(err);
        }
    };
    let (listener, early) = waiting.close()?;
    crate::warm::spawn(&paths.index_path);
    crate::temp_files::remove_old(&paths.tmp_dir);

    let (writer_tx, writer_rx) = unbounded();
    let shared = SharedState::new(paths, writer_tx, initial_cfg.clone(), counts, fast_index);
    shared.sync.configure(&initial_cfg);
    shared.find.refresh_book(&shared.paths.index_path);
    if !initial_cfg.root.is_empty() {
        shared.queue_index();
    }
    let writer = writer::Writer::new(conn, Arc::clone(&shared));
    let writer_thread = thread::spawn(move || writer.run(writer_rx, rescan_interval));
    let accept_shared = Arc::clone(&shared);
    let accept_thread = thread::spawn(move || accept_loop(early.into_iter().map(Ok).chain(listener.incoming()), &accept_shared, accept_failed));
    Ok(Some(ServerHandle {
        accept_thread,
        writer_thread,
        shared,
        lock,
    }))
}

type OpenIndex = (Connection, MailConfig, FastIndex, (i64, i64));

fn open_index(path: &Path, upgrading: impl FnOnce()) -> Result<OpenIndex, MailError> {
    let conn = open_writer_telling(path, upgrading)?;
    clear_search_results(&conn)?;
    let config = load_config(&conn)?.unwrap_or_default();
    let fast_index = FastIndex::load(&conn)?;
    let counts = rescan::read_counts(&conn)?;
    Ok((conn, config, fast_index, counts))
}

/// Run the daemon in the foreground until it is replaced (exits `Ok(())` if already running).
///
/// # Errors
/// Returns `MailError::Io` or `MailError::Db` on startup failure.
pub fn run_serve(paths: ServerPaths) -> Result<(), MailError> {
    if let Some(handle) = start_server(paths)? {
        // Freed as the process ends, and with it the last sync thread.
        std::mem::forget(handle.serve());
    }
    Ok(())
}

fn ensure_socket_dir(socket_path: &Path) -> Result<(), MailError> {
    if let Some(parent) = socket_path.parent()
        && !parent.exists()
    {
        std::fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(parent)?;
    }
    Ok(())
}

/// Serve every client of `incoming` until `closing`; those there are then.
/// `failed` waits, so look at `closing` again before each accept.
fn accept_loop(
    mut incoming: impl Iterator<Item = std::io::Result<UnixStream>>,
    shared: &Arc<SharedState>,
    failed: impl Fn(&std::io::Error),
) -> Vec<Session> {
    let open = || !shared.closing.load(Ordering::SeqCst);
    let mut sessions: Vec<Session> = Vec::new();
    while open() && let Some(stream) = incoming.next() && open() {
        let Ok(stream) = stream.inspect_err(&failed) else { continue };
        let Ok(served) = stream.try_clone() else { continue };
        let state = Arc::clone(shared);
        sessions.retain(|session| !session.thread.is_finished());
        sessions.push(Session {
            stream,
            thread: thread::spawn(move || handle_client(served, state)),
        });
    }
    sessions
}

fn handle_client(stream: UnixStream, shared: Arc<SharedState>) {
    let Ok(writer_stream) = stream.try_clone() else {
        return;
    };
    let (out, rx) = bounded(256);
    let hello = make_hello(&shared.paths.index_path.to_string_lossy());
    if let Ok(mut banner) = serde_json::to_string(&hello) {
        banner.push('\n');
        let _ = out.send(banner);
    }
    lock::hold(&shared.clients).push(out.clone());
    let writer = thread::spawn(move || client_write_loop(writer_stream, &rx));
    let reader = open_reader(&shared.paths.index_path).ok();
    let client = Client {
        shared,
        out,
        reader,
        named: Cell::new(false),
        slots: Slots::default(),
        jobs: RefCell::default(),
        searches: RefCell::default(),
    };
    client.serve(stream);
    client.searches.borrow().give_up_all();
    lock::hold(&client.shared.clients).retain(|other| !other.same_channel(&client.out));
    for job in client.jobs.take() {
        let _ = job.join();
    }
    // Only now is every slot on record.
    let slots = std::mem::take(&mut *lock::hold(&client.slots));
    for slot in slots {
        client.drop_slot(slot);
    }
    drop(client);
    let _ = writer.join();
}

fn client_write_loop(mut stream: UnixStream, rx: &Receiver<String>) {
    for line in rx {
        if stream.write_all(line.as_bytes()).is_err() || stream.flush().is_err() {
            break;
        }
    }
    // The accept loop has this socket too: closing it here is not enough.
    hang_up(&stream);
}

/// End `stream` for every handle to it. macOS refuses to shut both ways at
/// once when reading is shut already, as a daemon that retires does first,
/// and would leave the client waiting for an answer.
fn hang_up(stream: &UnixStream) {
    let _ = stream.shutdown(std::net::Shutdown::Write);
    let _ = stream.shutdown(std::net::Shutdown::Read);
}

fn reply(out: &Sender<String>, id: &Value, result: Result<Value, MailError>) -> bool {
    let line = match result {
        Ok(value) => format_result_line(id, &value),
        Err(error) => format_error_line(id, &error),
    };
    out.send(line).is_ok()
}

/// The read-only connection belongs to this socket's request thread.
/// Only the output queue and shared daemon state go to background work.
struct Client {
    shared: Arc<SharedState>,
    out: Sender<String>,
    reader: Option<Connection>,
    /// Whether it said `client`, and so gives no numbers.
    named: Cell<bool>,
    /// The search results kept for it: nobody else reads them.
    slots: Slots,
    /// Its requests answered in the background.
    jobs: RefCell<Vec<JoinHandle<()>>>,
    searches: RefCell<Searches>,
}

impl Client {
    fn serve(&self, stream: UnixStream) {
        let mut input = BufReader::new(stream);
        loop {
            let request = match read_bounded_line(&mut input, MAX_LINE_BYTES) {
                Ok(ReadLineResult::Eof) | Err(_) => break,
                Ok(ReadLineResult::TooLong) => Err(MailError::Invalid(
                    "request line exceeds 1 MiB limit".into(),
                )),
                Ok(ReadLineResult::Line(line)) if line.trim().is_empty() => continue,
                Ok(ReadLineResult::Line(line)) => {
                    serde_json::from_str(&line).map_err(MailError::Json)
                }
            };
            let connected = match request {
                Ok(req) => self.answer(req),
                Err(err) => reply(&self.out, &Value::Null, Err(err)),
            };
            if !connected {
                break;
            }
        }
    }

    fn dispatch(&self, req: RpcRequest) -> bool {
        let params = &req.params;
        let shared = &self.shared;
        // What a number names by now is no matter to a reader of before, which
        // shows it, but a change would reach other mail.
        if (self.named.get() || req.method == "tag")
            && let Err(err) = identity::refuse_numbers(params)
        {
            return reply(&self.out, &req.id, Err(err));
        }
        let result = match req.method.as_str() {
            "hello" => serde_json::to_value(make_hello(&shared.paths.index_path.to_string_lossy()))
                .map_err(MailError::Json),
            "client" => {
                self.named.set(true);
                Ok(json!({ "retiring": shared.retirement.asks(params) }))
            }
            "status" => serde_json::to_value(shared.snapshot_status()).map_err(MailError::Json),
            "search" => return self.search(&req),
            "cancel" => {
                self.searches.borrow().give_up(&params["id"]);
                Ok(json!({}))
            }
            "release" => self.release(params),
            "count" => self.count(params),
            "show" => parts::show(params, self),
            "tree" => return self.tree(&req),
            "hits" => return self.background(req, find::handle_hits),
            "filter" => return self.background(req, find::handle_filter),
            "addresses" => return find::handle_addresses(req, self),
            "tags" => self.tags(params),
            "part" => parts::part(params, self),
            "html" => parts::html(params, self),
            "tag" => self.query(&req.method, params).and_then(|query| handle_tag(query, params, shared)),
            "send" => return self.background(req, handle_send),
            "configure" => handle_configure(req.params, shared),
            "sync" => handle_sync(params, shared),
            other => Err(MailError::Unsupported(format!("unknown method: {other}"))),
        };
        reply(&self.out, &req.id, result)
    }

    // A slow file or network must not hold up the next request.
    fn background(
        &self,
        req: RpcRequest,
        handler: fn(&Value, &SharedState) -> Result<Value, MailError>,
    ) -> bool {
        let shared = Arc::clone(&self.shared);
        self.answer_later(req.id, req.method, move || handler(&req.params, &shared))
    }

    fn answer_later(&self, id: Value, method: String, answer: impl FnOnce() -> Result<Value, MailError> + Send + 'static) -> bool {
        let out = self.out.clone();
        let mut jobs = self.jobs.borrow_mut();
        jobs.retain(|job| !job.is_finished());
        jobs.push(thread::spawn(move || {
            let result = unfinished::survive(answer).unwrap_or_else(|| Err(unfinished::error(&method)));
            reply(&out, &id, result);
        }));
        true
    }

    /// One state of the index for all of `read`: a number it finds stays
    /// that mail's.  If opening at accept failed, retry just for this request.
    fn with_reader<T>(
        &self,
        read: impl FnOnce(&Connection) -> Result<T, MailError>,
    ) -> Result<T, MailError> {
        match &self.reader {
            Some(conn) => read(&*conn.unchecked_transaction()?),
            None => read(&*open_reader(&self.shared.paths.index_path)?.unchecked_transaction()?),
        }
    }

    /// The query of `params`, or as `change` that of mail to change, which
    /// `*`, all mail, cannot be a part of, nor a name no mail has: `tag` has the
    /// writer see to that, before whom more can go.  An older daemon knows no
    /// `change` and so changes nothing.
    fn query<'a>(&self, method: &str, params: &'a Value) -> Result<&'a str, MailError> {
        let Some(change) = params["change"].as_str() else {
            return req_str(params, "query");
        };
        let expr = parse_query(change)?;
        if expr.leaves().contains(&&Expr::All) {
            return Err(MailError::Query("`*' is all mail: name what to change".into()));
        }
        if method != "tag" {
            self.with_reader(|conn| refuse_gone(conn, &expr))?;
        }
        Ok(change)
    }

    /// Have the writer drop the result `slot`, after what it was asked before.
    fn drop_slot(&self, slot: i64) {
        lock::hold(&self.slots).remove(&slot);
        let _ = self.shared.writer_tx.send(WriteCmd::DropSearch(slot));
    }

    /// The list that `search` answered with a slot shows it no more.  Only one
    /// of this client's own is dropped.
    fn release(&self, params: &Value) -> Result<Value, MailError> {
        let slot = params["search"].as_i64().ok_or_else(|| MailError::Invalid("release needs the search it is of".into()))?;
        if lock::hold(&self.slots).contains(&slot) {
            self.drop_slot(slot);
        }
        Ok(json!({}))
    }

    fn count(&self, params: &Value) -> Result<Value, MailError> {
        let query = req_str(params, "query")?;
        let count = self.with_reader(|conn| {
            execute_count(conn, &*lock::read(&self.shared.fast_index)?, query, clock(params))
        })?;
        Ok(json!({ "count": count }))
    }

    fn tags(&self, params: &Value) -> Result<Value, MailError> {
        self.with_reader(|conn| {
            let index = lock::read(&self.shared.fast_index)?;
            let clock = clock(params);
            let tags = tag_counts(conn, &index, clock.now, clock.utc_offset)?;
            drop(index);
            Ok(json!({ "tags": tags, "folders": folders(conn)? }))
        })
    }

    /// Rows go first, then snippets to this socket alone.  Warm its filter after
    /// the snippets, off the request thread.
    fn tree(&self, req: &RpcRequest) -> bool {
        let (thread, rows, files) = match find::tree(&req.params, self) {
            Ok(tree) => tree,
            Err(err) => return reply(&self.out, &req.id, Err(err)),
        };
        if !reply(&self.out, &req.id, Ok(rows)) {
            return false;
        }
        let out = self.out.clone();
        let state = Arc::clone(&self.shared);
        thread::spawn(move || {
            let snippets = crate::db::tree::read_snippets(&files, TREE_PAYLOAD);
            let event = json!({ "thread": thread, "snippets": snippets });
            let _ = out.send(format_event_line("snippets", &event));
            if let Ok(conn) = open_reader(&state.paths.index_path) {
                let _ = state.find.thread_words(&conn, thread);
            }
        });
        true
    }
}

fn limit(params: &Value) -> Option<usize> {
    usize::try_from(params["limit"].as_u64()?).ok()
}

fn clock(params: &Value) -> Clock {
    Clock {
        now: now_unix(),
        utc_offset: params["utc_offset"].as_i64().unwrap_or(0),
    }
}

fn handle_send(params: &Value, shared: &SharedState) -> Result<Value, MailError> {
    let path_str = req_str(params, "path")?;
    let from = req_str(params, "from")?;
    let cfg = shared.config();
    let account = cfg.find_account_by_from(from)?;
    let spool = Path::new(path_str);
    let raw = std::fs::read(spool)
        .map_err(|e| MailError::Invalid(format!("cannot read message {}: {e}", spool.display())))?;
    let receipt = send_message(&account, &raw)?;
    let sent = shared.sync.sent_folder(&cfg.root, &account);
    let copied = unfinished::survive(|| keep_sent_copy(&cfg, &account, sent, &raw, shared))
        .unwrap_or_else(|| Err(unfinished::error("")));
    Ok(accepted(receipt.message_id, copied, spool))
}

/// Once accepted, never invite a resend. Release the spool only after a
/// local copy was saved, settings require none, or the server keeps its own.
/// Otherwise report the copy failure and leave the accepted bytes in place.
fn accepted(message_id: Option<String>, copied: Result<(), MailError>, spool: &Path) -> Value {
    let mut reply = json!({ "message_id": message_id.unwrap_or_default() });
    match copied {
        Ok(()) => {
            let _ = std::fs::remove_file(spool);
        }
        Err(err) => reply["sent_copy_error"] = err.to_string().into(),
    }
    reply
}

fn keep_sent_copy(
    cfg: &MailConfig,
    account: &AccountConfig,
    sent: SentFolder,
    raw: &[u8],
    shared: &SharedState,
) -> Result<(), MailError> {
    if cfg.readonly {
        return Ok(());
    }
    let local = match sent {
        SentFolder::NotListed | SentFolder::NoMatch => account.saves_local_sent(),
        SentFolder::Mapped(mode) => mode == crate::net::SyncMode::PullPush,
        SentFolder::Uncertain => {
            let _ = shared.sync.request(Some(&account.name));
            return Err(MailError::Invalid(format!("cannot confirm the Sent folder for {}", account.name)));
        }
    };
    if !local {
        let _ = shared.sync.request(Some(&account.name));
        return Ok(());
    }
    if cfg.root.is_empty() {
        return Err(MailError::Invalid("no mail root for the Sent copy".into()));
    }
    let root = expand_tilde(&cfg.root);
    let (sent_dir, folder) = resolve_sent_folder(&root, &account.maildir, account.sent_folder());
    let path = write_sent_maildir_copy(&sent_dir, raw)?;
    // The copy is kept: what the index misses now, a rescan finds.
    if shared.write(|reply| WriteCmd::IndexSentFile { path, folder, reply }).is_err() {
        shared.queue_index();
    }
    Ok(())
}

fn handle_tag(query: &str, params: &Value, shared: &SharedState) -> Result<Value, MailError> {
    let add = opt_str_list(params, "add")?;
    let remove = opt_str_list(params, "remove")?;
    let seen = match &params["seen"] {
        Value::Null => None,
        seen => Some(req_str(params, "seen").map(str::to_owned).map_err(|_| MailError::Invalid(format!("seen is no text: {seen}")))?),
    };
    let count = shared.write(|reply| {
        WriteCmd::Tag(TagCmd {
            query: query.to_owned(),
            shown: params["shown"] == true,
            seen,
            change: params["change"].is_string(),
            add,
            remove,
            clock: clock(params),
            reply,
        })
    })?;
    Ok(json!({ "messages": count }))
}

fn handle_configure(params: Value, shared: &SharedState) -> Result<Value, MailError> {
    let config = serde_json::from_value(params)?;
    shared.write(|reply| WriteCmd::Configure { config, reply })?;
    Ok(json!({}))
}

fn handle_sync(params: &Value, shared: &SharedState) -> Result<Value, MailError> {
    let account = match &params["account"] {
        Value::Null => None,
        Value::String(name) => Some(name.as_str()),
        other => return Err(MailError::Invalid(format!("account is not a name: {other}"))),
    };
    if params["dry_run"] == true {
        let cfg = shared.config();
        let reports = dry_run_accounts(&cfg, &shared.paths.index_path, account)?;
        return Ok(json!({ "accounts": reports }));
    }
    shared.sync.request(account)?;
    if account.is_none() {
        shared.queue_index();
    }
    Ok(json!({}))
}

fn req_str<'a>(params: &'a Value, key: &str) -> Result<&'a str, MailError> {
    params
        .get(key)
        .and_then(Value::as_str)
        .ok_or_else(|| MailError::Invalid(format!("missing string parameter '{key}'")))
}

fn req_i64(params: &Value, key: &str) -> Result<i64, MailError> {
    params
        .get(key)
        .and_then(Value::as_i64)
        .ok_or_else(|| MailError::Invalid(format!("missing integer parameter '{key}'")))
}

fn opt_str_list(params: &Value, key: &str) -> Result<Vec<String>, MailError> {
    let Some(val) = params.get(key) else {
        return Ok(Vec::new());
    };
    let arr = val
        .as_array()
        .ok_or_else(|| MailError::Invalid(format!("parameter '{key}' must be an array")))?;
    let mut out = Vec::with_capacity(arr.len());
    for item in arr {
        let s = item
            .as_str()
            .ok_or_else(|| MailError::Invalid(format!("'{key}' items must be strings")))?;
        out.push(s.to_owned());
    }
    Ok(out)
}
