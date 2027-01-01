//! Questions of the session store (`romacs_agent_log::rows::index`), answered from
//! the VM's index of it. Until that is read the asking turn parks behind
//! its worker; where a turn cannot wait it gets t, never a scan in place,
//! but for a prefix's ids, which the names and a stat for each match tell.
use super::super::Kind;
use super::{Fault, Leaf, Next, Out, Result, Scanned, Step, Value, gated, number, rows};
use crate::worker_jobs::{Pool, Ticket};
use rows::index::{Beside, Found, Group, Index, Job, Name, State, Store, System, Taking, Term};
use rows::{IdQuery, Prefixes};
use std::collections::{HashMap, HashSet};
use std::io;
use std::path::{Path, PathBuf};

/// The store's clocks are the host's, which a world build tracks, and its
/// looks run on a worker of ours.
pub(super) const SYSTEM: System = System { monotonic, clock: crate::host::clock, alive: crate::host::process_alive, start };

#[cfg(not(test))]
use crate::host::monotonic;
#[cfg(test)]
use tests::monotonic;

/// One worker: a turn waiting for a look queues behind it.
fn pool() -> io::Result<&'static Pool> {
    static POOL: std::sync::OnceLock<Option<Pool>> = std::sync::OnceLock::new();
    POOL.get_or_init(|| Pool::new("agent-index", 1)).as_ref().ok_or_else(|| io::Error::other("could not start the worker"))
}

fn start(job: Job) -> io::Result<Taking> {
    #[cfg(test)]
    tests::LOOKS.set(tests::LOOKS.get() + 1);
    #[cfg(test)]
    let ahead = tests::AHEAD.get();
    let ticket: Ticket<io::Result<Found>> = pool()?.start(move |stop| {
        #[cfg(test)]
        tests::AHEAD.set(ahead);
        #[cfg(test)]
        let root = job.root().to_owned();
        #[cfg(test)]
        let stop = &|| { tests::hold(&root, stop); stop() };
        job.run(stop)
    }, || Err(io::Error::other("the scan failed")))?;
    Ok(Box::new(move || ticket.take()))
}

pub(crate) enum Query {
    /// The first of a group that a filter's words match, with those busy.
    Window(Group, usize, Vec<Term>, HashSet<String>),
    /// The newest of a parent's children, or of every session.
    Rows(Option<String>, usize),
    Named(Name, String),
    /// Every session and its parent.
    Outline,
    Directories,
    Since(Option<i64>),
    Ids(IdQuery),
    /// Whether the look under way is over.
    Looked,
    /// By parent and request.
    Requested(Option<String>, String),
}

/// What a question does while the store is read.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Wait {
    /// Its turn waits.
    Park,
    /// It gets t.
    Not,
    /// It is answered as of the last look, or gets t before the first.
    Held,
}

/// A question as it waits for the store.
pub(crate) struct Ask {
    root: PathBuf,
    query: Query,
    /// When it was asked, where an answer from before then will not do.
    at: Option<std::time::Instant>,
}

/// LIMIT as a count, nil for no limit.
fn at_most(limit: Value) -> Result<usize> {
    if limit == Value::NIL { return Ok(usize::MAX); }
    let limit = limit.as_integer().map_err(|_| Fault::Wrong("integerp", limit))?;
    Ok(usize::try_from(limit).unwrap_or(0))
}

pub(super) fn failed(error: &std::io::Error) -> Fault { Fault::Error(format!("Agent rows: {error}")) }

impl Leaf<'_> {
    pub(crate) fn agent_rows_window(&mut self, root: Value, beside: Value, limit: Value, [group, now, words]: [Value; 3]) -> Next {
        let group = match self.symbol_name_ref(group)? {
            "nil" => Group::Open,
            "settled" => Group::Settled,
            "all" => Group::All,
            "roots" => Group::Roots,
            "delegated" => Group::Delegated,
            "active" => Group::Active,
            _ => return Err(Fault::Error("Unknown group of agent sessions".to_owned())),
        };
        let wait = self.agent_rows_wait(now)?;
        let words = self.list_elements(words)?.into_iter()
            .map(|word| Ok(match self.pair(word) {
                Some(_) => Term::directories(self.list_elements(word)?.into_iter()
                    .map(|name| self.string_text(name)).collect::<Result<Vec<_>>>()?),
                None => Term::from(self.string_text(word)?.as_str()),
            })).collect::<Result<_>>()?;
        let (loaded, busy) = if beside == Value::NIL { (Value::NIL, Value::NIL) } else {
            self.pair(beside).ok_or_else(|| Fault::Wrong("consp", beside))?
        };
        let busy = self.agent_rows_ids_of(busy)?;
        self.agent_ask(root, Query::Window(group, at_most(limit)?, words, busy), loaded, wait)
    }

    pub(crate) fn agent_rows_all(&mut self, root: Value, parent: Value, skip: Value, limit: Value, now: Value) -> Next {
        let (parent, wait) = (self.agent_rows_opt_str(parent)?, self.agent_rows_wait(now)?);
        self.agent_ask(root, Query::Rows(parent, at_most(limit)?), skip, wait)
    }

    pub(crate) fn agent_rows_outline(&mut self, root: Value, now: Value) -> Next {
        let wait = self.agent_rows_wait(now)?;
        self.agent_ask(root, Query::Outline, Value::NIL, wait)
    }

    pub(crate) fn agent_rows_directories(&mut self, root: Value, now: Value) -> Next {
        let wait = self.agent_rows_wait(now)?;
        self.agent_ask(root, Query::Directories, Value::NIL, wait)
    }

    pub(crate) fn agent_rows_named(&mut self, root: Value, kind: Value, name: Value, now: Value) -> Next {
        let kind = match self.symbol_name_ref(kind)? {
            "title" => Name::Title,
            "conversation" => Name::Conversation,
            "import" => Name::Import,
            _ => return Err(Fault::Error("Unknown kind of agent session name".to_owned())),
        };
        let (name, wait) = (self.string_text(name)?, self.agent_rows_wait(now)?);
        self.agent_ask(root, Query::Named(kind, name), Value::NIL, wait)
    }

    fn agent_rows_wait(&self, now: Value) -> Result<Wait> {
        Ok(match self.symbol_name_ref(now)? { "nil" => Wait::Park, "held" => Wait::Held, _ => Wait::Not })
    }

    pub(crate) fn agent_rows_since(&mut self, root: Value, place: Value) -> Next {
        let place = if place == Value::NIL { None } else {
            Some(place.as_integer().map_err(|_| Fault::Wrong("integerp", place))?)
        };
        self.agent_ask(root, Query::Since(place), Value::NIL, Wait::Park)
    }

    pub(crate) fn agent_rows_ids(&mut self, root: Value, prefix: Value, unrecorded: bool) -> Next {
        let query = IdQuery { prefixes: self.agent_id_prefixes(prefix)?, unrecorded };
        self.agent_ask(root, Query::Ids(query), Value::NIL, Wait::Park)
    }

    pub(crate) fn agent_rows_requested(&mut self, root: Value, parent: Value, request: Value, skip: Value) -> Next {
        let query = Query::Requested(self.agent_rows_opt_str(parent)?, self.string_text(request)?);
        self.agent_ask(root, query, skip, Wait::Park)
    }

    /// Session ID's row under ROOT, from its own files until the store is read.
    pub(crate) fn agent_rows_one(&mut self, root: Value, id: Value) -> Out {
        gated()?;
        let (root, id) = (self.file_name_path(root)?, self.string_text(id)?);
        match self.vm.agent_logs.store.one(&root, &id).map_err(|error| failed(&error))? {
            Some(row) => self.agent_row_value(&row),
            None => Ok(Value::NIL),
        }
    }

    pub(crate) fn agent_rows_place(&mut self, root: Value) -> Out {
        gated()?;
        let (root, inline) = (self.file_name_path(root)?, self.vm.isolate_has_parent());
        let place = self.vm.agent_logs.store.place(&root, inline).map_err(|error| failed(&error))?;
        Value::integer(place).map_err(Fault::Error)
    }

    /// Have ROOT's store compared where it is not watched; with WAIT, wait
    /// for that and any other look under way.
    pub(crate) fn agent_rows_compare(&mut self, root: Value, wait: bool) -> Next {
        gated()?;
        let (path, inline) = (self.file_name_path(root)?, self.vm.isolate_has_parent());
        let store = &mut self.vm.agent_logs.store;
        if !wait { return store.compare(&path, inline).map(|()| Step::Done(Value::NIL)).map_err(|error| failed(&error)); }
        let ask = Ask { root: path, query: Query::Looked, at: store.behind() };
        self.agent_answer(ask, Value::NIL, Wait::Park)
    }

    fn agent_id_prefixes(&self, prefix: Value) -> Result<Option<Prefixes>> {
        if prefix == Value::NIL { return Ok(None); }
        let texts = match self.vm.list_values(prefix) {
            Ok(items) => items.into_iter().map(|item| self.string_text(item)).collect::<Result<_>>()?,
            Err(_) => vec![self.string_text(prefix)?],
        };
        Ok(Some(Prefixes::new(texts)))
    }

    fn agent_ask(&mut self, root: Value, query: Query, skip: Value, wait: Wait) -> Next {
        gated()?;
        // Missed, a request asked again would start a second session.
        let at = matches!(query, Query::Requested(..)).then(monotonic);
        self.agent_answer(Ask { root: self.file_name_path(root)?, query, at }, skip, wait)
    }

    /// ASK's answer, leaving out SKIP, now or once the store is read, as
    /// WAIT says; t where this turn cannot wait.
    pub(super) fn agent_answer(&mut self, ask: Ask, skip: Value, wait: Wait) -> Next {
        // Out of the VM while Lisp values are made; no Lisp runs meanwhile.
        let mut store: Store = std::mem::replace(&mut self.vm.agent_logs.store, Store::new(SYSTEM));
        let answer = match store.ask(&ask.root, ask.at, self.vm.isolate_has_parent()) {
            Ok(state) => store.index().filter(|_| state == State::Ready || wait == Wait::Held)
                .map(|index| {
                    let behind = match state { State::Reading => "reading", State::Ready if store.behind().is_some() => "comparing", State::Ready => "nil" };
                    self.agent_answer_from(index, &ask.query, skip, behind)
                }),
            Err(error) => Some(Err(failed(&error))),
        };
        self.vm.agent_logs.store = store;
        if let Some(answer) = answer { return answer.map(Step::Done); }
        let Ask { root, query, at } = ask;
        if wait != Wait::Park || self.agent_wait_would_block() { return self.agent_answer_in_place(&root, &query).map(Step::Done); }
        // Names need no file read: one listing answers a start sooner.
        let ticket = match query {
            Query::Ids(query) => super::names()?.start(move |stop| {
                #[cfg(test)]
                let stop = &|| { tests::hold(&root, stop); stop() };
                Scanned::Ids(rows::list_ids(&root, &query, stop))
            }, || Scanned::Failed),
            query => pool().and_then(|pool| pool.start(move |_| Scanned::Store(Ask { root, query, at }), || Scanned::Failed)),
        };
        self.job_park(ticket.map_err(|error| failed(&error))?, &[skip])
    }

    /// What can be told of QUERY with the store not read: a prefix's
    /// sessions, or t. A start's lookup, UNRECORDED, can be made again.
    fn agent_answer_in_place(&mut self, root: &Path, query: &Query) -> Out {
        match query {
            Query::Ids(query) if query.prefixes.is_some() && !query.unrecorded => {
                let ids = rows::list_ids(root, query, &|| false).map_err(|error| failed(&error))?;
                Ok(self.agent_ids_list(&ids))
            }
            _ => Ok(Value::TRUE),
        }
    }

    /// Whether waiting here would hold up the editor: its host parks turns,
    /// and this one cannot. A batch process has no other turn to hold up.
    pub(super) fn agent_wait_would_block(&self) -> bool {
        self.vm.host_parks() && !(self.vm.may_park() && self.vm.turn_blocks_at().is_none())
    }

    fn agent_answer_from(&mut self, index: &Index, query: &Query, skip: Value, behind: &str) -> Out {
        match query {
            Query::Window(group, limit, words, busy) => {
                let beside = Beside { loaded: self.agent_rows_ids_of(skip)?, busy: busy.clone() };
                let window = index.window(*group, *limit, words, &beside);
                let rows = self.agent_rows_list(&window.rows)?;
                let behind = self.intern(behind);
                Ok(self.plist(&[(":rows", rows), (":more", number(window.more as u64)?),
                                (":total", number(window.total as u64)?), (":stale", behind)]))
            }
            Query::Rows(parent, limit) => {
                let rows = index.rows(parent.as_deref(), *limit, self.agent_rows_skips(skip)?);
                self.agent_rows_list(&rows)
            }
            Query::Looked => Ok(Value::NIL),
            Query::Outline => Ok(self.agent_outline(index)),
            Query::Directories => Ok(self.agent_directories(index)),
            Query::Named(kind, name) => Ok(self.agent_ids_list(&index.named(*kind, name))),
            Query::Since(place) => {
                let ids = self.agent_ids_list(&place.map(|place| index.since(place)).unwrap_or_default());
                let place = Value::integer(index.place_now()).map_err(Fault::Error)?;
                Ok(self.cons(ids, place))
            }
            Query::Ids(query) => Ok(self.agent_ids_list(&index.ids(query))),
            Query::Requested(parent, request) => {
                let id = index.requested(parent.as_deref(), request, self.agent_rows_skips(skip)?);
                Ok(self.opt_str(id.as_deref()))
            }
        }
    }

    /// INDEX's sessions as (ID . PARENT), newest first, a parent's string
    /// shared by its children.
    fn agent_outline(&mut self, index: &Index) -> Value {
        let mut parents: HashMap<&str, Value> = HashMap::new();
        let mut rows = Vec::new();
        for row in index.outline() {
            let parent = row.parent.as_deref().map_or(Value::NIL, |id| *parents.entry(id).or_insert_with(|| self.string(id)));
            let id = self.string(&row.id);
            rows.push(self.cons(id, parent));
        }
        self.vm.list_value(&rows)
    }

    /// Each directory INDEX's sessions worked in, as (CWD . LAST-TIME).
    fn agent_directories(&mut self, index: &Index) -> Value {
        let rows: Vec<Value> = index.directories().into_iter().map(|(cwd, last)| {
            let (cwd, last) = (self.string(cwd), self.float(last));
            self.cons(cwd, last)
        }).collect();
        self.vm.list_value(&rows)
    }

    /// Whether SKIP, a list of ids or a table, has an id. A table is asked
    /// for the few matched, not read: it may hold every session loaded. One
    /// that only Lisp can ask is refused before any row is.
    fn agent_rows_skips(&mut self, skip: Value) -> Result<impl FnMut(&str) -> bool> {
        let listed = if self.kind(skip) == Kind::HashTable {
            self.vm.declaration_hash_get(skip, Value::NIL).map_err(Fault::Error)?;
            None
        } else {
            Some(self.agent_rows_ids_of(skip)?)
        };
        Ok(move |id: &str| {
            if let Some(ids) = &listed { return ids.contains(id); }
            let key = self.string(id);
            matches!(self.vm.declaration_hash_get(skip, key), Ok(Some(_)))
        })
    }

    pub(super) fn agent_ids_list(&mut self, ids: &[String]) -> Value {
        let ids: Vec<Value> = ids.iter().map(|id| self.string(id)).collect();
        self.vm.list_value(&ids)
    }
}

#[cfg(test)]
mod tests;
