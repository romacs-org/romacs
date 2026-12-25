//! The daemon's only writable connection, search slots and Maildir rescan schedule.

use super::{Reply, SearchCmd, SharedState, TagCmd, WriteCmd, rescan};
use crate::db::index::index_sent_file;
use crate::db::schema::save_config;
use crate::db::search::{drop_search_result, execute_search};
use crate::db::tag::{TagEdit, apply_tags_with_index};
use crate::model::{MailConfig, MailError};
use crate::sync::store::{CommitOutcome, SyncCommit, apply_commit_with_partial};
use crossbeam_channel::{Receiver, RecvTimeoutError};
use rusqlite::Connection;
use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::Ordering;
use std::time::{Duration, Instant};

pub(super) struct Writer {
    conn: Connection,
    shared: Arc<SharedState>,
    next_search_id: i64,
    /// Why the index in memory may lack what is committed, as clients were told.
    index_failure: Option<String>,
}

impl Writer {
    pub(super) fn new(conn: Connection, shared: Arc<SharedState>) -> Self {
        Self {
            conn,
            shared,
            next_search_id: 1,
            index_failure: None,
        }
    }

    pub(super) fn run(mut self, rx: Receiver<WriteCmd>, interval: Duration) {
        let mut last_rescan = Instant::now();
        while !self.shared.shutdown.load(Ordering::SeqCst) {
            let wait = interval.saturating_sub(last_rescan.elapsed());
            if wait.is_zero() {
                self.rescan(true);
                last_rescan = Instant::now();
                continue;
            }
            match rx.recv_timeout(wait) {
                Ok(WriteCmd::Shutdown) | Err(RecvTimeoutError::Disconnected) => break,
                Err(RecvTimeoutError::Timeout) => {}
                Ok(cmd) => {
                    let rescanned =
                        matches!(cmd, WriteCmd::TriggerIndex | WriteCmd::Configure { .. });
                    self.apply(cmd);
                    if rescanned {
                        last_rescan = Instant::now();
                    }
                }
            }
        }
        drop(rx); // Disconnect senders before closing SQLite.
    }

    fn rescan(&mut self, quiet: bool) {
        let config = self.shared.config().unwrap_or_default();
        if !config.root.is_empty() {
            rescan::run_index_pass(&mut self.conn, &config, &self.shared, quiet, &mut self.index_failure);
        }
    }

    fn apply(&mut self, cmd: WriteCmd) {
        match cmd {
            WriteCmd::Shutdown => {}
            WriteCmd::Configure { config, reply } => self.configure(&config, &reply),
            WriteCmd::MaterializeSearch(cmd) => self.materialize(&cmd),
            WriteCmd::DropSearch(id) => {
                let _ = drop_search_result(&self.conn, id);
            }
            WriteCmd::Tag(cmd) => self.tag(&cmd),
            WriteCmd::SyncCommit { mut commit, reply } => {
                let _ = reply.send(self.sync_commit(&mut commit));
            }
            WriteCmd::ApplySpamModel(model) => {
                rescan::apply_spam_model(&mut self.conn, model, &self.shared);
            }
            WriteCmd::IndexSentFile {
                path,
                folder,
                reply,
            } => self.index_sent_file(&path, &folder, &reply),
            WriteCmd::TriggerIndex => {
                self.shared.index_queued.store(false, Ordering::SeqCst);
                self.rescan(false);
            }
        }
    }

    fn materialize(&mut self, cmd: &SearchCmd) {
        let id = cmd.replace.unwrap_or_else(|| {
            let id = self.next_search_id;
            self.next_search_id += 1;
            id
        });
        let result = execute_search(
            &mut self.conn,
            self.shared.fast_index.read().ok().as_deref(),
            &cmd.query,
            cmd.clock,
            id,
            cmd.limit,
        );
        let _ = cmd.reply.send(result);
    }

    fn configure(&mut self, config: &MailConfig, reply: &Reply<()>) {
        if let Err(err) = save_config(&self.conn, config) {
            let _ = reply.send(Err(err));
            return;
        }
        if let Ok(mut current) = self.shared.config.lock() {
            *current = config.clone();
        }
        self.shared.sync.configure(config);
        let _ = reply.send(Ok(()));
        if !config.root.is_empty() {
            rescan::run_index_pass(&mut self.conn, config, &self.shared, false, &mut self.index_failure);
        }
    }

    fn tag(&mut self, cmd: &TagCmd) {
        let edit = TagEdit {
            query: &cmd.query,
            shown: cmd.shown,
            add: &cmd.add,
            remove: &cmd.remove,
            clock: cmd.clock,
            readonly: self.shared.config.lock().is_ok_and(|c| c.readonly),
        };
        let result = apply_tags_with_index(
            &mut self.conn,
            self.shared.fast_index.read().ok().as_deref(),
            &edit,
        );
        match result {
            Ok(tags) => {
                // Tags add no message and no thread: the counts stay.
                let all = self.shared.index_status().threads;
                let taken_in = self.shared.refresh_index(&self.conn, &tags.changed_threads, all);
                self.note(taken_in);
                let _ = cmd.reply.send(Ok(tags.messages_changed));
                if !tags.changed_threads.is_empty() {
                    self.shared.emit_changed(&tags.changed_threads);
                }
                if let Some(why) = tags.not_learnt {
                    self.shared.emit_failed("spam-train", &why);
                }
            }
            Err(err) => {
                let _ = cmd.reply.send(Err(err));
            }
        }
    }

    fn publish(&mut self, threads: &[i64]) {
        let taken_in = self.shared.publish_index(&self.conn, Some(threads)).map(drop);
        self.note(taken_in);
    }

    /// Say when the index in memory could not take in what is committed; the
    /// next index pass that succeeds makes up for it.
    fn note(&mut self, taken_in: Result<(), MailError>) {
        if let Err(err) = taken_in {
            let why = err.to_string();
            self.shared.emit_failed("index", &why);
            self.index_failure = Some(why);
        }
    }

    fn sync_commit(&mut self, commit: &mut SyncCommit) -> Result<CommitOutcome, MailError> {
        let cfg = self.shared.config().unwrap_or_default();
        let (out, result) = apply_commit_with_partial(&mut self.conn, &cfg, commit);
        // A failed pass can still have published a prefix.
        if !out.changed_threads.is_empty() {
            if !commit.new_files.is_empty() || !commit.staged_files.is_empty() {
                self.shared.find.refresh_book(&self.shared.paths.index_path);
            }
            self.publish(&out.changed_threads);
            self.shared.emit_status(false);
            self.shared.emit_changed(&out.changed_threads);
        }
        result.map(|()| out)
    }

    fn index_sent_file(&mut self, path: &Path, folder: &str, reply: &Reply<()>) {
        match index_sent_file(&mut self.conn, path, folder) {
            Ok(threads) => {
                self.publish(&threads);
                if !threads.is_empty() {
                    self.shared.find.refresh_book(&self.shared.paths.index_path);
                }
                let _ = reply.send(Ok(()));
                self.shared.emit_status(false);
                if !threads.is_empty() {
                    self.shared.emit_changed(&threads);
                }
            }
            Err(err) => {
                let _ = reply.send(Err(err));
            }
        }
    }
}
