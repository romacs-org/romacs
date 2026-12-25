//! The harness logs a VM pages (`prims/agent_log.rs`): each transcript
//! the `romacs-agent-log` crate opened, under a fixnum handle that is also its
//! hole's token. The crate reads the files itself, a page at a time, never
//! past a fill's cap; a page's lines become Lisp strings only as it gives
//! them.
use super::{Fault, Leaf, Out, Value};
use crate::prim::{Next, Step};
use romacs_agent_log::romacs_index::{LookupResult, RequestVal, RomacsIndexCache, ScanErr};
use romacs_agent_log::rows::{self, SessionRow};
use romacs_agent_log::transcripts::{self, ScannedTranscript, TranscriptHarness, TranscriptPlace};
use romacs_agent_log::{Budget, Direction, Error, Format, Item, Log, Page, SeamKind, Transcript};
use std::collections::{HashMap, HashSet};
use std::path::PathBuf;

mod store;

type Result<T> = std::result::Result<T, Fault>;

/// The transcripts open in a VM, by handle: this process's files, which an
/// image never holds. A restored or copied VM has none open, and a handle
/// its Lisp kept names none: its handles begin at the clock's microseconds
/// when it first opens one, past any an earlier VM gave.
pub(crate) struct AgentLogs {
    /// The last handle given, 0 before the first.
    last: i64,
    open: HashMap<i64, Transcript>,
    /// Exclusive `owner.lock` handles held by this process, keyed by state root.
    owner_locks: HashMap<PathBuf, std::fs::File>,
    /// The looks at the store turns' waits park on, given up with the VM.
    // CELL(Plain)
    scans: crate::worker_jobs::JobTickets<Scanned>,
    /// The session store as this VM last read it.
    pub(crate) store: rows::index::Store,
    /// Per-VM bounded incremental index cache for session `romacs.jsonl` files.
    romacs_indices: RomacsIndexCache,
}

impl Default for AgentLogs {
    fn default() -> Self {
        Self {
            last: 0, open: HashMap::new(), owner_locks: HashMap::new(), scans: crate::worker_jobs::JobTickets::default(),
            store: rows::index::Store::new(store::SYSTEM), romacs_indices: RomacsIndexCache::default(),
        }
    }
}

/// What a turn that waited on the store goes on with, as a worker leaves it.
pub(crate) enum Scanned {
    /// The store's names, listed while its files were still read.
    Ids(std::io::Result<Vec<String>>),
    /// The store was read: its question is asked again.
    Store(store::Ask),
    Transcripts(Vec<ScannedTranscript>),
    /// The turns a journal saw end.
    Turns(std::io::Result<u64>),
    Failed,
}

/// Read on the turn that asked (`job_wait.rs`).
impl super::job_wait::Parked for Scanned {
    const SITE: &'static str = "agent-rows";
    const WAITING: &'static str = "Waiting for the agent store";
    fn waits(vm: &mut crate::Vm) -> &mut crate::worker_jobs::JobTickets<Self> {
        &mut vm.agent_logs.scans
    }
    fn finish(self, cx: &mut Leaf<'_>, args: &[Value]) -> Next {
        match self {
            Scanned::Ids(ids) => Ok(Step::Done(cx.agent_ids_list(&ids.map_err(|error| store::failed(&error))?))),
            Scanned::Transcripts(found) => cx.agent_transcripts_list(&found).map(Step::Done),
            Scanned::Store(ask) => cx.agent_answer(ask, args[0], store::Wait::Park),
            Scanned::Turns(turns) => number(turns.map_err(|error| journal_failed(&error))?).map(Step::Done),
            Scanned::Failed => Err(Fault::Error("Agent rows: the scan failed".into())),
        }
    }
}

/// One worker for listings of names, never behind a look at every file.
fn names() -> Result<&'static crate::worker_jobs::Pool> {
    static POOL: std::sync::OnceLock<Option<crate::worker_jobs::Pool>> = std::sync::OnceLock::new();
    POOL.get_or_init(|| crate::worker_jobs::Pool::new("agent-rows", 1)).as_ref()
        .ok_or_else(|| Fault::Error("Agent rows: could not start the worker".into()))
}

/// One worker for the harnesses' transcripts, which holds up no session.
fn transcript_scans() -> Result<&'static crate::worker_jobs::Pool> {
    static POOL: std::sync::OnceLock<Option<crate::worker_jobs::Pool>> = std::sync::OnceLock::new();
    POOL.get_or_init(|| crate::worker_jobs::Pool::new("agent-transcripts", 1)).as_ref()
        .ok_or_else(|| Fault::Error("Agent transcripts: could not start the worker".into()))
}

/// One worker for whole passes over a journal, which hold up no other look.
fn journal_counts() -> Result<&'static crate::worker_jobs::Pool> {
    static POOL: std::sync::OnceLock<Option<crate::worker_jobs::Pool>> = std::sync::OnceLock::new();
    POOL.get_or_init(|| crate::worker_jobs::Pool::new("agent-journals", 1)).as_ref()
        .ok_or_else(|| Fault::Error("Agent journal: could not start the worker".into()))
}

fn journal_failed(error: &std::io::Error) -> Fault { Fault::Error(format!("Agent journal: {error}")) }

/// The crate's ERROR as Lisp's `error`.
fn fault(error: &Error) -> Fault {
    match error {
        Error::NoHole(handle) => Fault::Error(format!("Agent log {handle} has nothing unread")),
        Error::Io(_, text) => Fault::Error(format!("Agent log: {text}")),
    }
}

/// Reading harness logs is an effect a world build does not perform.
fn gated() -> Result<()> {
    crate::host::agent_log_gate().map_err(|error| Fault::Error(format!("Agent log: {error}")))
}

impl Leaf<'_> {
    /// LOGS, a list of a file name or (FILE . END), as the crate's logs.
    fn agent_log_logs(&self, logs: Value) -> Result<Vec<Log>> {
        let entries = self.vm.list_values(logs).map_err(|_| Fault::Wrong("listp", logs))?;
        entries.into_iter().map(|entry| {
            let (file, end) = self.pair(entry).unwrap_or((entry, Value::NIL));
            let end = if end == Value::NIL { None } else {
                Some(end.as_integer().ok().and_then(|end| u64::try_from(end).ok()).ok_or_else(|| Fault::Wrong("natnump", end))?)
            };
            Ok(Log { path: self.file_name_path(file)?, end })
        }).collect()
    }

    /// Open LOGS for HARNESS (`claude` default, `codex`, or `journal`): its handle, or nil when empty.
    pub(crate) fn agent_log_open(&mut self, logs: Value, harness: Value) -> Out {
        gated()?;
        let format = if harness == Value::NIL {
            Format::Claude
        } else {
            match self.symbol_name_ref(harness)? {
                "claude" => Format::Claude,
                "codex" => Format::Codex,
                "journal" => Format::Journal,
                _ => return Err(Fault::Wrong("romacs-agent-log-harness-p", harness)),
            }
        };
        let logs = self.agent_log_logs(logs)?;
        let handle = match self.vm.agent_logs.last {
            0 => crate::host::clock().duration_since(std::time::UNIX_EPOCH).map_or(0, |since| {
                i64::try_from(since.as_micros()).unwrap_or(0)
            }),
            last => last,
        } + 1;
        let value = Value::integer(handle).map_err(Fault::Error)?;
        let token = u64::try_from(handle).map_err(|_| Fault::Error("Agent log handles are spent".into()))?;
        match Transcript::open_with(&logs, token, format) {
            Ok((transcript, Some(_))) => {
                self.vm.agent_logs.last = handle;
                self.vm.agent_logs.open.insert(handle, transcript);
                Ok(value)
            }
            Ok((_, None)) => Ok(Value::NIL),
            Err(error) => Err(fault(&error)),
        }
    }

    /// Fill HANDLE's hole from DIRECTION by BUDGET, (LINES BYTES SCAN).
    pub(crate) fn agent_log_fill(&mut self, handle: i64, direction: Value, budget: [i64; 3]) -> Out {
        gated()?;
        let direction = match self.symbol_name_ref(direction)? {
            "up" => Direction::Up,
            "down" => Direction::Down,
            _ => return Err(Fault::Wrong("romacs-agent-log-direction-p", direction)),
        };
        let [lines, bytes, scan] = budget.map(|n| u64::try_from(n).unwrap_or(0));
        let budget = Budget { lines: usize::try_from(lines).unwrap_or(usize::MAX), bytes, scan };
        let token = u64::try_from(handle).unwrap_or(u64::MAX);
        let transcript = self.vm.agent_logs.open.get_mut(&handle).ok_or_else(|| fault(&Error::NoHole(token)))?;
        let page = transcript.fill(token, direction, budget).map_err(|error| fault(&error))?;
        self.agent_log_page(page)
    }

    /// Close HANDLE's transcript.
    pub(crate) fn agent_log_close(&mut self, handle: i64) {
        self.vm.agent_logs.open.remove(&handle);
    }

    /// The turns the `journal.jsonl` at PATH saw end up to seq UPTO, counted
    /// on a worker while the turn waits; nil where it cannot wait.
    pub(crate) fn agent_journal_turns(&mut self, path: Value, upto: i64) -> Next {
        gated()?;
        let path = self.file_name_path(path)?;
        if self.agent_wait_would_block() { return Ok(Step::Done(Value::NIL)); }
        let upto = u64::try_from(upto).unwrap_or(0);
        let ticket = journal_counts()?.start(
            move |stop| Scanned::Turns(romacs_agent_log::journal::count_turns(&path, upto, stop)), || Scanned::Failed);
        self.job_park(ticket.map_err(|error| journal_failed(&error))?, &[])
    }

    /// Which of IDS the journal at PATH names as inputs.
    pub(crate) fn agent_journal_inputs(&mut self, path: Value, ids: Value) -> Out {
        gated()?;
        let path = self.file_name_path(path)?;
        let mut steps = super::quit_poll::Steps::default();
        let mut pending = HashSet::new();
        for id in self.list_elements(ids)? {
            if steps.tick() { self.native_poll()?; }
            pending.insert(self.string_text(id)?);
        }
        let (complete, matched) = romacs_agent_log::journal::inputs(&path, pending, || self.native_poll())?;
        let mut result = Value::NIL;
        for id in matched {
            if steps.tick() { self.native_poll()?; }
            let value = self.string(&id);
            result = self.cons(value, result);
        }
        Ok(self.cons(Value::from_bool(complete), result))
    }

    /// PAGE as `romacs--harness-log-fill` gives it.
    fn agent_log_page(&mut self, page: Page) -> Out {
        let mut items = Vec::with_capacity(page.items.len());
        let mut more = false;
        for item in page.items {
            let (kind, segment, offset, last) = match item {
                Item::Hole(_) => {
                    more = true;
                    continue;
                }
                Item::Line(line) => ("line", line.segment, line.offset, self.string(&line.text)),
                Item::Seam(seam) => {
                    let kind = self.intern(if seam.kind == SeamKind::Earlier { "earlier" } else { "summarized" });
                    ("seam", seam.segment, seam.offset, kind)
                }
                Item::Large(large) => ("large", large.segment, large.offset, number(large.len)?),
            };
            let kind = self.intern(kind);
            items.push(self.vm.list_value(&[kind, number(segment as u64)?, number(offset)?, last]));
        }
        let items = self.vm.list_value(&items);
        let fields = [
            (":items", items),
            (":hole", Value::from_bool(more)),
            (":writing", Value::from_bool(page.writing)),
            (":scanned", number(page.scanned)?),
            (":unpaired", number(page.unpaired as u64)?),
            (":torn", number(page.torn as u64)?),
        ];
        let mut plist = Vec::with_capacity(fields.len() * 2);
        for (key, value) in fields {
            plist.push(self.intern(key));
            plist.push(value);
        }
        Ok(self.vm.list_value(&plist))
    }

    /// Parse an optional Lisp string.
    fn agent_rows_opt_str(&self, value: Value) -> Result<Option<String>> {
        if value == Value::NIL {
            return Ok(None);
        }
        Ok(Some(self.string_text(value)?))
    }

    /// The ID strings of a Lisp list, or a table's keys.
    fn agent_rows_ids_of(&self, value: Value) -> Result<HashSet<String>> {
        if value == Value::NIL {
            return Ok(HashSet::new());
        }
        let items = if self.kind(value) == super::Kind::HashTable {
            self.vm.declaration_hash_entries(value).map_err(Fault::Error)?.into_iter().map(|(id, _)| id).collect()
        } else {
            self.vm.list_values(value).map_err(|_| Fault::Wrong("listp", value))?
        };
        let mut set = HashSet::with_capacity(items.len());
        for item in items {
            set.insert(self.string_text(item)?);
        }
        Ok(set)
    }

    fn opt_str(&mut self, text: Option<&str>) -> Value {
        text.map_or(Value::NIL, |s| self.string(s))
    }

    /// Encode one `SessionRow` in the order `romacs-agent-store--row-of` reads.
    fn agent_row_value(&mut self, row: &SessionRow) -> Out {
        let opt_f = |f: Option<f64>, cx: &mut Self| f.map_or(Value::NIL, |v| cx.float(v));
        let opt_i = |n: Option<i64>| -> Result<Value> {
            match n {
                Some(v) => Value::integer(v).map_err(Fault::Error),
                None => Ok(Value::NIL),
            }
        };
        let fields = [
            self.string(&row.id),
            self.string(&row.dir),
            self.string(&row.harness),
            self.string(&row.provider),
            self.opt_str(row.model.as_deref()),
            self.opt_str(row.title.as_deref()),
            self.opt_str(row.cwd.as_deref()),
            self.opt_str(row.parent.as_deref()),
            self.string(row.state.as_str()),
            opt_f(row.last_time, self),
            opt_f(row.cost, self),
            opt_i(row.input_seq)?,
            Value::integer(row.done_seq).map_err(Fault::Error)?,
            opt_i(row.seen_seq)?,
            opt_i(row.settled_seq)?,
            self.opt_str(row.effort.as_deref()),
            Value::integer(row.plan).map_err(Fault::Error)?,
            self.opt_str(row.permission_mode.as_deref()),
            opt_i(row.context_used)?,
            opt_i(row.context_window)?,
            opt_f(row.resume_time, self),
            Value::integer(row.failed).map_err(Fault::Error)?,
            opt_i(row.plan_offer)?,
            self.opt_str(row.config_dir.as_deref()),
            self.opt_str(row.harness_session.as_deref()),
            self.opt_str(row.imported_path.as_deref()),
            Value::integer(row.owed).map_err(Fault::Error)?,
            opt_i(row.turns)?,
            opt_f(row.created, self),
            opt_f(row.ended_at, self),
        ];
        Ok(self.vm.list_value(&fields))
    }

    /// Encode a slice of `SessionRow` into a Lisp list.
    fn agent_rows_list(&mut self, rows: &[SessionRow]) -> Out {
        let mut out = Vec::with_capacity(rows.len());
        for row in rows {
            out.push(self.agent_row_value(row)?);
        }
        Ok(self.vm.list_value(&out))
    }

    /// Manage exclusive `owner.lock` ownership for an agents state root.
    pub(crate) fn agent_owner_lock(&mut self, root: Value, action: Value) -> Out {
        gated()?;
        let root = self.file_name_path(root)?;
        // HOST(std::fs, pure): normalize agents state root path for owner-lock key
        let key = std::fs::canonicalize(&root).unwrap_or_else(|_| root.clone());
        match self.symbol_name_ref(action)? {
            "held" => Ok(Value::from_bool(self.vm.agent_logs.owner_locks.contains_key(&key))),
            "release" => {
                self.vm.agent_logs.owner_locks.remove(&key);
                Ok(Value::TRUE)
            }
            "acquire" => {
                if self.vm.agent_logs.owner_locks.contains_key(&key) {
                    return Ok(Value::TRUE);
                }
                match rows::try_lock_owner(&root).map_err(|e| Fault::Error(format!("Agent owner lock: {e}")))? {
                    Some(file) => {
                        // HOST(std::fs, pure): normalize newly created state root path for owner-lock key
                        let key = std::fs::canonicalize(&root).unwrap_or(root);
                        self.vm.agent_logs.owner_locks.insert(key, file);
                        Ok(Value::TRUE)
                    }
                    None => Ok(Value::NIL),
                }
            }
            other => Err(Fault::Error(format!("Unknown owner lock action: {other}"))),
        }
    }

    fn parse_transcript_harness(&self, value: Value) -> Result<TranscriptHarness> {
        match self.symbol_name_ref(value)? {
            "claude" => Ok(TranscriptHarness::Claude),
            "codex" => Ok(TranscriptHarness::Codex),
            other => Err(Fault::Error(format!("Unsupported native transcript harness: {other}"))),
        }
    }

    /// Incrementally describe one Claude/Codex transcript file up to 1 MiB.
    pub(crate) fn agent_transcript_describe(&mut self, path: Value, size: i64, harness: Value) -> Out {
        gated()?;
        let path = self.file_name_path(path)?;
        let size = u64::try_from(size.max(0)).unwrap_or(0);
        let head = transcripts::describe_file(&path, size, self.parse_transcript_harness(harness)?);
        let id = self.opt_str(head.id.as_deref());
        let cwd = self.opt_str(head.cwd.as_deref());
        let prompt = self.opt_str(head.prompt.as_deref());
        Ok(self.plist(&[(":unreadable", Value::from_bool(head.unreadable)), (":id", id), (":cwd", cwd), (":prompt", prompt)]))
    }

    fn decode_transcript_places(&self, places: Value) -> Result<Vec<TranscriptPlace>> {
        let items = self.vm.list_values(places).map_err(|_| Fault::Wrong("listp", places))?;
        let mut out = Vec::with_capacity(items.len());
        for entry in items {
            let parts = self.vm.list_values(entry).map_err(|_| Fault::Wrong("listp", entry))?;
            if parts.len() < 4 {
                return Err(Fault::Error("Transcript place must be (DIR HARNESS PROVIDER CONFIG-DIR)".into()));
            }
            out.push(TranscriptPlace {
                dir: self.file_name_path(parts[0])?,
                harness: self.parse_transcript_harness(parts[1])?,
                provider: self.string_text(parts[2])?,
                config_dir: self.agent_rows_opt_str(parts[3])?,
            });
        }
        Ok(out)
    }

    fn decode_transcript_cache(&self, cache: Value) -> Result<HashMap<String, (u64, f64)>> {
        if cache == Value::NIL { return Ok(HashMap::new()); }
        let items = self.vm.list_values(cache).map_err(|_| Fault::Wrong("listp", cache))?;
        let mut out = HashMap::with_capacity(items.len());
        for entry in items {
            let parts = self.vm.list_values(entry).map_err(|_| Fault::Wrong("listp", entry))?;
            if parts.len() >= 3
                && let Some(size) = parts[1].as_integer().ok().and_then(|n| u64::try_from(n).ok())
                && let Some(mtime) = self.number_value(parts[2])
            {
                out.insert(self.string_text(parts[0])?, (size, mtime));
            }
        }
        Ok(out)
    }

    fn encode_scanned_transcript(&mut self, item: &ScannedTranscript) -> Out {
        let fields = [
            (":cached", Value::from_bool(item.cached)), (":unreadable", Value::from_bool(item.unreadable)),
            (":path", self.string(&item.path)), (":size", number(item.size)?),
            (":mtime", self.float(item.mtime)), (":harness", self.intern(item.harness.as_str())),
            (":provider", self.string(&item.provider)), (":config-dir", self.opt_str(item.config_dir.as_deref())),
            (":id", self.opt_str(item.id.as_deref())), (":cwd", self.opt_str(item.cwd.as_deref())),
            (":prompt", self.opt_str(item.prompt.as_deref())),
        ];
        Ok(self.plist(&fields))
    }

    /// Scan configured Claude/Codex transcript places up to LIMIT newest per
    /// place, on a worker while the turn waits.
    pub(crate) fn agent_transcripts_scan(&mut self, places: Value, limit: i64, cache: Value) -> Next {
        gated()?;
        let places = self.decode_transcript_places(places)?;
        let limit = usize::try_from(limit.max(0)).unwrap_or(0);
        let cache = self.decode_transcript_cache(cache)?;
        let ticket = transcript_scans()?.start(
            move |stop| Scanned::Transcripts(transcripts::scan_transcripts(&places, limit, &cache, stop)), || Scanned::Failed);
        self.job_park(ticket.map_err(|error| Fault::Error(format!("Agent transcripts: {error}")))?, &[])
    }

    fn agent_transcripts_list(&mut self, items: &[ScannedTranscript]) -> Out {
        let mut out = Vec::with_capacity(items.len());
        for item in items {
            out.push(self.encode_scanned_transcript(item)?);
        }
        Ok(self.vm.list_value(&out))
    }

    /// Incrementally look up `UUIDS` (nil for all) in session `romacs.jsonl` at `PATH`.
    pub(crate) fn agent_romacs_lookup(&mut self, path: Value, uuids: Value, limit: i64) -> Out {
        gated()?;
        let path = self.file_name_path(path)?;
        let limit = usize::try_from(limit.max(0)).unwrap_or(0);
        let ids = if uuids == Value::NIL {
            None
        } else {
            let mut out = Vec::new();
            for item in self.list_elements(uuids)? {
                out.push(self.string_text(item)?);
            }
            Some(out)
        };
        let mut cache = std::mem::take(&mut self.vm.agent_logs.romacs_indices);
        let found = cache.lookup(&path, ids.as_deref(), limit, || self.native_poll());
        self.vm.agent_logs.romacs_indices = cache;
        match found.map_err(|error| match error {
            ScanErr::Quit(quit) => quit,
            ScanErr::Io(error) => Fault::Error(format!("Agent answers: {error}")),
        })? {
            Some(result) => self.encode_romacs_lookup(result),
            None => Ok(Value::NIL),
        }
    }

    fn encode_romacs_lookup(&mut self, result: LookupResult) -> Out {
        let mut reqs = Vec::with_capacity(result.requests.len());
        for (uuid, val) in result.requests {
            let key = self.string(&uuid);
            let encoded = match val {
                RequestVal::Int(n) => Value::integer(n).map_err(Fault::Error)?,
                RequestVal::Str(s) => self.string(&s),
                RequestVal::Json(raw) => {
                    let tag = self.intern("json");
                    let text = self.string(&raw);
                    self.cons(tag, text)
                }
            };
            reqs.push(self.cons(key, encoded));
        }
        let mut answers = Vec::with_capacity(result.answers.len());
        for (uuid, bucket) in result.answers {
            let key = self.string(&uuid);
            let total = number(bucket.total as u64)?;
            let lines: Vec<Value> = bucket.lines.iter().map(|l| self.string(l)).collect();
            let list = self.vm.list_value(&lines);
            let tail = self.cons(total, list);
            answers.push(self.cons(key, tail));
        }
        let fields = [
            (":requests", self.vm.list_value(&reqs)),
            (":answers", self.vm.list_value(&answers)),
            (":scanned", number(result.scanned)?),
        ];
        Ok(self.plist(&fields))
    }
}

/// N as a fixnum.
fn number(n: u64) -> Out {
    i64::try_from(n).map_err(|_| Fault::Error("Agent log offset past a fixnum".into())).and_then(|n| Value::integer(n).map_err(Fault::Error))
}

#[cfg(test)]
mod tests {
    use romacs_core::{Step, TurnId, Wait, Woke};
    use std::path::Path;
    use std::time::Duration;

    pub(super) fn vm() -> crate::Vm {
        let mut vm = crate::Vm::new();
        vm.share_quit_signal(std::sync::Arc::new(crate::QuitSignal::new()));
        vm.enter_busy();
        vm
    }

    pub(super) fn text(vm: &mut crate::Vm, form: &str) -> String {
        vm.eval_source(form).and_then(crate::Local::display).unwrap()
    }

    /// Three sessions, each with a manifest at its own mtime.
    pub(super) fn corpus(root: &Path) {
        for (n, id) in (0..).zip(["aa000001", "bb000002", "cc000003"]) {
            std::fs::create_dir_all(root.join(id)).unwrap();
            let manifest = root.join(id).join("manifest.json");
            std::fs::write(&manifest, format!("{{\"id\":\"{id}\"}}")).unwrap();
            let time = std::time::UNIX_EPOCH + Duration::from_secs(1_700_000_000 + n);
            std::fs::File::open(&manifest).unwrap().set_modified(time).unwrap();
        }
    }

    /// Resume ID until it ends, each wake its descriptor's readiness.
    pub(super) fn resumed(vm: &mut crate::Vm, id: TurnId, mut step: Step) {
        while let Step::Waiting(Wait::Poll { fds, .. }) = &step {
            let woke = crate::subprocess::poll(fds, Some(Duration::from_secs(10))).unwrap();
            assert!(woke.iter().any(|&r| r != 0), "the scan answered");
            text(vm, "(garbage-collect)");
            step = vm.resume_turn(id, Woke::Polled(woke)).unwrap();
        }
        assert_eq!(step, Step::Done);
    }

}

/// A long journal is counted while other turns run, and a quit ends the
/// wait; one that cannot be read is an error, never no turns.
#[cfg(test)]
#[test]
fn a_journal_s_turns_are_counted_while_other_turns_run() {
    use romacs_core::{Step, TurnId, Woke};
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("journal.jsonl");
    std::fs::write(&path, "{\"out\":{\"type\":\"result\"},\"seq\":1}\n".repeat(200_000)).unwrap();
    let mut vm = tests::vm();
    let count = |name: &str| format!("(setq {name} (condition-case nil (romacs--journal-turn-count {path:?} 1) (quit 'quit)))");
    let quit = vm.run_turn(TurnId(1), &count("first")).unwrap();
    let step = vm.run_turn(TurnId(2), &count("second")).unwrap();
    assert!(matches!((&quit, &step), (Step::Waiting(_), Step::Waiting(_))), "both turns parked");
    assert_eq!(tests::text(&mut vm, "(+ 1 1)"), "2", "another turn runs");
    assert_eq!(vm.resume_turn(TurnId(1), Woke::Quit).unwrap(), Step::Done);
    tests::resumed(&mut vm, TurnId(2), step);
    assert_eq!(tests::text(&mut vm, "(list first second)"), "(quit 200000)");
    let missing = format!("(condition-case nil (romacs--journal-turn-count {:?} 1) (error 'failed))", dir.path().join("none"));
    let step = vm.run_turn(TurnId(3), &format!("(setq third {missing})")).unwrap();
    tests::resumed(&mut vm, TurnId(3), step);
    assert_eq!(tests::text(&mut vm, "third"), "failed");
}

#[cfg(test)]
#[test]
fn journal_inputs_reports_partial_results_and_signals_argument_errors() -> crate::Result<()> {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("journal.jsonl");
    std::fs::write(&path, b"{\"in\":{\"romacsQueued\":\"sent\"}}\ntorn").unwrap();
    let mut vm = crate::Vm::new();
    let path = serde_json::to_string(&path).unwrap();
    let query = format!(r#"(equal (romacs--journal-inputs {path} '("sent" "other" "sent")) '(nil "sent"))"#);
    assert!(vm.eval_source(&query)?.is_t());
    for args in ["nil nil", r#""" '("id" . 1)"#, r#""" '(42)"#] {
        let query = format!("(condition-case nil (romacs--journal-inputs {args}) (wrong-type-argument t))");
        assert!(vm.eval_source(&query)?.is_t(), "{args}");
    }
    Ok(())
}
