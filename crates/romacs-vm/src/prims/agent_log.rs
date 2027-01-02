//! Agent harnesses' own logs read a page at a time (the `romacs-agent-log` crate,
//! over `prim/leaf/agent_log.rs`): a transcript open in this VM is a
//! fixnum handle, which also names its one unread part, its hole.
use super::{Integer, Value};

// (romacs--harness-log-open LOGS &optional HARNESS): open LOGS, a session's
// logs in order, each a file name, or (FILE . END) read to END bytes; a log
// is read to its size now otherwise. Optional HARNESS is `claude' (default),
// `codex', or `journal'. Return a handle, a fixnum, naming the transcript and
// its hole, all of it unread; nil when the logs hold no byte. A log that
// cannot be read signals `error'.
defsubr! { name = "romacs--harness-log-open", gnu = "romacs:agent-log", effect = Global,
fn agent_log_open(cx, logs: Value; optional harness: Value) {
    cx.agent_log_open(logs, harness)
}}

// (romacs--harness-log-fill HANDLE DIRECTION LINES BYTES SCAN): read the hole
// of HANDLE's transcript from its end (DIRECTION `up') or its start
// (`down'), about LINES lines and BYTES bytes shown and SCAN bytes read, no
// fill reading past the crate's cap. Return (:items ITEMS :hole MORE
// :writing W :scanned N :unpaired N :torn N :unread COUNTS :before START).
// COUNTS is an alist of unread record type names and counts. START is
// (nil SEGMENT OFFSET) for resuming up, nil down. ITEMS in file order,
// each (line SEGMENT OFFSET TEXT), TEXT a log line's JSON; (seam SEGMENT
// OFFSET KIND), KIND `earlier' or `summarized', before the line at OFFSET
// (one a later fill tells may sit below lines an earlier page gave);
// (large SEGMENT OFFSET LENGTH), a record too long to show. MORE is
// non-nil while some of the hole is unread, before ITEMS reading up and
// after them reading down. A handle with nothing unread signals `error'.
defsubr! { name = "romacs--harness-log-fill", gnu = "romacs:agent-log", effect = Global,
fn agent_log_fill(cx, handle: Integer, direction: Value, lines: Integer, bytes: Integer, scan: Integer) {
    cx.agent_log_fill(handle.0, direction, [lines.0, bytes.0, scan.0])
}}

// (romacs--harness-log-close HANDLE): close HANDLE's transcript, its files
// with it. A handle closed already, or never given, is nothing to close.
defsubr! { name = "romacs--harness-log-close", gnu = "romacs:agent-log", effect = Global,
fn agent_log_close(cx, handle: Integer) -> Value {
    cx.agent_log_close(handle.0);
    Value::NIL
}}

// (romacs--journal-turn-count PATH UPTO): count the turns `journal.jsonl' at
// PATH saw end up to seq UPTO, by scanning wire turn-end markers. The scan
// runs on a worker while the caller's turn waits parked; C-g gives it up. A
// turn that cannot park gets nil.
defsubr! { name = "romacs--journal-turn-count", gnu = "romacs:agent-log", effect = Global,
fn agent_journal_turns(cx, path: Value, upto: Integer) -> Next {
    cx.agent_journal_turns(path, upto.0)
}}

// (romacs--journal-inputs PATH IDS): find queued or joined input IDs in
// PATH's journal. Return (COMPLETE . MATCHED-IDS), each matching string
// in IDS once. If COMPLETE is nil, the remaining IDs are uncertain.
defsubr! { name = "romacs--journal-inputs", gnu = "romacs:agent-log", effect = Global,
fn agent_journal_inputs(cx, path: Value, ids: Value) {
    cx.quittable(|cx| cx.agent_journal_inputs(path, ids))
}}

// The session store's rows, from this VM's index of the sessions under ROOT
// (`romacs_agent_log::rows::index`), read whole once on a worker and then kept
// current with what any process writes. Until it is read, the caller's turn
// waits parked, and C-g ends its wait; a turn that cannot park gets t.

// (romacs--agent-rows-window ROOT BESIDE LIMIT &optional GROUP NOW WORDS):
// return (:rows ROWS :more MORE :total N :stale STALE), ROWS the LIMIT first
// of GROUP (every one for nil), newest first. BESIDE is (LOADED . BUSY), each
// a list of ids or a table by them: those left out, and those not loaded that
// wait on a worker, which no file of theirs says. GROUP is nil for the root
// sessions not settled, of which the most urgent and then the newest are
// first, or for the newest of others `settled', `roots', settled or not,
// `delegated', `active', those at work or asking, or `all'. Of roots, ROWS has
// every session waiting on the user or busy, and those above it, too. WORDS,
// strings, are what GROUP's sessions must each hold in their title, directory,
// provider or model, in any case; `parent:ID' there lists ID's children
// instead of roots. One that is a list (DIRECTORY) is held by the sessions of
// that very directory. The settled, and those WORDS choose, come with what is
// open under them. MORE is how many were left out, N how many GROUP has
// besides LOADED, whatever the WORDS. With NOW, get t rather than wait, unless
// NOW is `held': then the answer is as the store was last read, STALE being
// `reading' if it is being read again and `comparing' if it is looked at for
// changes meanwhile, else nil.
defsubr! { name = "romacs--agent-rows-window", gnu = "romacs:agent-log", effect = Global,
fn agent_rows_window(cx, root: Value, beside: Value, limit: Value; optional group: Value, now: Value, words: Value) -> Next {
    cx.agent_rows_window(root, beside, limit, [group, now, words])
}}

// (romacs--agent-rows-compare ROOT &optional WAIT): where the files under
// ROOT cannot be watched, have them compared with what was last read, on a
// worker, once however often that is asked meanwhile; answers stay as they
// are until it is over. With WAIT, wait for that, and for the store to be
// read at all, instead: nil once it is over, t where the turn cannot wait.
defsubr! { name = "romacs--agent-rows-compare", gnu = "romacs:agent-log", effect = Global,
fn agent_rows_compare(cx, root: Value; optional wait: Value) -> Next {
    cx.agent_rows_compare(root, wait != Value::NIL)
}}

// (romacs--agent-rows-all ROOT PARENT LOADED &optional LIMIT NOW): the rows
// of the sessions under ROOT, or with PARENT of its direct children, newest
// first, but for the keys of LOADED, a table or a list; with LIMIT, no more.
// NOW is as for `romacs--agent-rows-window'.
defsubr! { name = "romacs--agent-rows-all", gnu = "romacs:agent-log", effect = Global,
fn agent_rows_all(cx, root: Value, parent: Value, loaded: Value; optional limit: Value, now: Value) -> Next {
    cx.agent_rows_all(root, parent, loaded, limit, now)
}}

// (romacs--agent-rows-outline ROOT &optional NOW): every session under ROOT
// as (ID . PARENT), newest first: what a list of them all starts from. NOW
// is as for `romacs--agent-rows-window'.
defsubr! { name = "romacs--agent-rows-outline", gnu = "romacs:agent-log", effect = Global,
fn agent_rows_outline(cx, root: Value; optional now: Value) -> Next {
    cx.agent_rows_outline(root, now)
}}

// (romacs--agent-rows-directories ROOT &optional NOW): each directory the
// sessions under ROOT worked in as (CWD . LAST-TIME), the latest of any
// there. NOW is as for `romacs--agent-rows-window'.
defsubr! { name = "romacs--agent-rows-directories", gnu = "romacs:agent-log", effect = Global,
fn agent_rows_directories(cx, root: Value; optional now: Value) -> Next {
    cx.agent_rows_directories(root, now)
}}

// (romacs--agent-rows-named ROOT KIND NAME &optional NOW): the ids of the
// sessions under ROOT of that very NAME, by KIND their `title', their
// harness's id of the `conversation', or the transcript they were an `import'
// of. NOW is as for `romacs--agent-rows-window'.
defsubr! { name = "romacs--agent-rows-named", gnu = "romacs:agent-log", effect = Global,
fn agent_rows_named(cx, root: Value, kind: Value, name: Value; optional now: Value) -> Next {
    cx.agent_rows_named(root, kind, name, now)
}}

// (romacs--agent-rows-one ROOT ID): session ID's row under ROOT as a keyword
// plist (omitting nil/false fields, including `:status-seq' and `:attention'),
// or nil when absent. It never waits: until the store is read, ID's own files are.
defsubr! { name = "romacs--agent-rows-one", gnu = "romacs:agent-log", effect = Global,
fn agent_rows_one(cx, root: Value, id: Value) {
    cx.agent_rows_one(root, id)
}}

// (romacs--agent-rows-ids ROOT PREFIX &optional UNRECORDED): list the ids of
// the sessions under ROOT that begin with PREFIX, a string or a list of them
// (nil for all).  With UNRECORDED, those with no manifest.json yet too.
// While the store is read, one listing of its names answers. A turn that
// cannot wait gets a PREFIX's sessions as they are then, from the names and
// a stat for each match, and t only for a nil PREFIX or with UNRECORDED.
defsubr! { name = "romacs--agent-rows-ids", gnu = "romacs:agent-log", effect = Global,
fn agent_rows_ids(cx, root: Value, prefix: Value; optional unrecorded: Value) -> Next {
    cx.agent_rows_ids(root, prefix, unrecorded != Value::NIL)
}}

// (romacs--agent-rows-place ROOT): the place, an integer, after every change
// to the sessions under ROOT so far. It never waits, and has them read.
defsubr! { name = "romacs--agent-rows-place", gnu = "romacs:agent-log", effect = Global,
fn agent_rows_place(cx, root: Value) {
    cx.agent_rows_place(root)
}}

// (romacs--agent-rows-since ROOT PLACE): return (IDS . NEXT-PLACE), IDS the
// sessions under ROOT made, written or removed since PLACE; none for nil.
defsubr! { name = "romacs--agent-rows-since", gnu = "romacs:agent-log", effect = Global,
fn agent_rows_since(cx, root: Value, place: Value) -> Next {
    cx.agent_rows_since(root, place)
}}

// (romacs--agent-rows-requested ROOT PARENT REQUEST LOADED): return the id of
// the newest session under ROOT matching PARENT and REQUEST, or nil, but for
// the keys of LOADED, a table or a list.
defsubr! { name = "romacs--agent-rows-requested", gnu = "romacs:agent-log", effect = Global,
fn agent_rows_requested(cx, root: Value, parent: Value, request: Value, loaded: Value) -> Next {
    cx.agent_rows_requested(root, parent, request, loaded)
}}

// (romacs--agent-owner-lock ROOT ACTION): manage exclusive ownership of
// ROOT/owner.lock: ACTION is `acquire' (returns t if owned or newly locked,
// nil if another process holds it), `held' (t if held by this VM), or
// `release' (drops this VM's lock and returns t).
defsubr! { name = "romacs--agent-owner-lock", gnu = "romacs:agent-log", effect = Global,
fn agent_owner_lock(cx, root: Value, action: Value) {
    cx.agent_owner_lock(root, action)
}}

// (romacs--agent-transcript-describe PATH SIZE HARNESS &optional START):
// read one candidate from the first MiB. Return (:id ID :cwd CWD :record
// JSON :end NEXT-BYTE :scanned BYTES :reason SYMBOL). Identity comes from the first read.
defsubr! { name = "romacs--agent-transcript-describe", gnu = "romacs:agent-log", effect = Global,
fn agent_transcript_describe(cx, path: Value, size: Integer, harness: Value; optional start: Value) -> Next {
    cx.agent_transcript_describe(path, size.0, harness, start)
}}

// (romacs--agent-transcripts-scan SOURCE LIMIT CACHE): rank a directory
// (DIR HARNESS PROVIDER CONFIG-DIR [ARCHIVES]) once or consume a continuation handle.
// CACHE lists (PATH SIZE MTIME) already described. Return (NEXT . ENTRIES)
// with up to LIMIT heads. Give NEXT to the next scan or harness-log-close.
// Non-nil ARCHIVES includes compressed Codex sources, 'audit also visits
// archived_sessions outside the history list. For compressed files :end is nil and
// :following holds any more candidates from the same bounded pass.
// The turn waits parked on a worker and C-g gives it up.
defsubr! { name = "romacs--agent-transcripts-scan", gnu = "romacs:agent-log", effect = Global,
fn agent_transcripts_scan(cx, source: Value, limit: Integer, cache: Value) -> Next {
    cx.agent_transcripts_scan(source, limit.0, cache)
}}

// (romacs--agent-romacs-lookup PATH UUIDS LIMIT): look up turn UUIDS (a list
// of strings, or nil for all) in session `romacs.jsonl' at PATH, retaining up
// to LIMIT raw answer JSON lines per turn. Uses a per-VM incremental cache.
// Return (:requests ALIST :answers ALIST :scanned BYTES), or nil when absent.
// A file that is there and cannot be read signals `error'.
defsubr! { name = "romacs--agent-romacs-lookup", gnu = "romacs:agent-log", effect = Global,
fn agent_romacs_lookup(cx, path: Value, uuids: Value, limit: Integer) {
    cx.quittable(|cx| cx.agent_romacs_lookup(path, uuids, limit.0))
}}

// (romacs--journal-notes PATH TYPE &optional FROM END): scan `journal.jsonl'
// at PATH between byte offsets FROM (default 0) and END (default EOF) for
// note records whose `note.type' equals TYPE. Return a list of raw JSON
// strings for each matching `note' object, oldest first, or nil when absent.
defsubr! { name = "romacs--journal-notes", gnu = "romacs:agent-log", effect = Global,
fn agent_journal_notes(cx, path: Value, note_type: Value; optional from: Value, end: Value) {
    cx.quittable(|cx| cx.agent_journal_notes(path, note_type, from, end))
}}

// (romacs--journal-first-seq PATH): return the integer `seq' of the first
// newline-terminated JSON record within the first 64 KiB of PATH, or nil.
// Signals a file error when PATH cannot be opened or read.
defsubr! { name = "romacs--journal-first-seq", gnu = "romacs:agent-log", effect = Global,
fn agent_journal_first_seq(cx, path: Value) {
    cx.quittable(|cx| cx.agent_journal_first_seq(path))
}}

// (romacs--journal-last-seq PATH &optional END): return the integer `seq' of
// the last journal record before byte END (default EOF) in PATH, scanning up
// to 64 KiB backward, or nil when absent or no record matches.
defsubr! { name = "romacs--journal-last-seq", gnu = "romacs:agent-log", effect = Global,
fn agent_journal_last_seq(cx, path: Value; optional end: Value) {
    cx.quittable(|cx| cx.agent_journal_last_seq(path, end))
}}

// (romacs--journal-after-seq PATH SEQ &optional LIMIT AT): scan `journal.jsonl'
// at PATH backward from EOF for record SEQ. Return the byte offset after
// that record's line (or where it begins when AT is non-nil), `beyond' when
// LIMIT bytes before EOF hold no match and earlier bytes remain, or nil.
defsubr! { name = "romacs--journal-after-seq", gnu = "romacs:agent-log", effect = Global,
fn agent_journal_after_seq(cx, path: Value, seq: Integer; optional limit: Value, at: Value) {
    cx.quittable(|cx| cx.agent_journal_after_seq(path, seq.0, limit, at))
}}

// (romacs--journal-line-at PATH FROM &optional END): return (START . SEQ)
// for the first newline-terminated line starting at or after byte FROM
// before byte END (default EOF) in PATH, SEQ nil when the line carries no
// record seq; or nil when no whole line starts there.
defsubr! { name = "romacs--journal-line-at", gnu = "romacs:agent-log", effect = Global,
fn agent_journal_line_at(cx, path: Value, from: Integer; optional end: Value) {
    cx.quittable(|cx| cx.agent_journal_line_at(path, from.0, end))
}}

// (romacs--journal-past-seq PATH SEQ): binary-search `journal.jsonl' at PATH
// for the first record with seq >= SEQ. Return (AT . BEFORE), AT the byte
// offset of that record (or nil when none) and BEFORE the seq of the record
// before it (or nil).
defsubr! { name = "romacs--journal-past-seq", gnu = "romacs:agent-log", effect = Global,
fn agent_journal_past_seq(cx, path: Value, seq: Integer) {
    cx.quittable(|cx| cx.agent_journal_past_seq(path, seq.0))
}}

// (romacs--journal-run-note-at PATH START END STARTED): return the byte
// offset in PATH between START and END of the last `run' note whose timestamp
// `t' lies within 60 seconds of STARTED, or nil.
defsubr! { name = "romacs--journal-run-note-at", gnu = "romacs:agent-log", effect = Global,
fn agent_journal_run_note_at(cx, path: Value, start: Integer, end: Integer, started: Value) {
    cx.quittable(|cx| cx.agent_journal_run_note_at(path, start.0, end.0, started))
}}

// (romacs--journal-agy-cut-p PATH AT): return t when `journal.jsonl' at PATH
// can be replayed cleanly from byte AT without splitting an active ACP
// `session/prompt' steer, scanning at most 64 KiB before AT; else nil.
defsubr! { name = "romacs--journal-agy-cut-p", gnu = "romacs:agent-log", effect = Global,
fn agent_journal_agy_cut_p(cx, path: Value, at: Integer) {
    cx.quittable(|cx| cx.agent_journal_agy_cut_p(path, at.0))
}}
