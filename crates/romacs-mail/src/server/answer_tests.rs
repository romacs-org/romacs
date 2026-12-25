//! A change to what was shown reaches that mail alone, over the wire.

use super::tests::{call, connect, serve};
use super::ServerHandle;
use serde_json::{Value, json};
use std::io::BufReader;
use std::os::unix::net::UnixStream;
use std::path::Path;

/// A daemon with one mail, `One`, and a client of it.
struct Mail {
    dir: tempfile::TempDir,
    handle: ServerHandle,
    socket: BufReader<UnixStream>,
    scans: u64,
}

impl Mail {
    fn new() -> Self {
        let dir = tempfile::tempdir().unwrap();
        let handle = serve(dir.path());
        let socket = connect(&handle);
        Self { dir, handle, socket, scans: 0 }
    }

    /// The reply to METHOD, past the events that come before it.
    fn ask(&mut self, method: &str, params: &Value) -> Value {
        let mut line = call(&mut self.socket, &json!({"id": 1, "method": method, "params": params}));
        loop {
            let reply: Value = serde_json::from_str(&line).unwrap();
            if reply["id"] == 1 {
                return reply;
            }
            line = super::tests::line(&mut self.socket);
        }
    }

    fn answer(&mut self, query: &str) -> Value {
        self.ask("search", &json!({"query": query}))["result"]["answer"].clone()
    }

    fn count(&mut self, query: &str) -> Value {
        self.ask("count", &json!({"query": query}))["result"]["count"].clone()
    }

    fn tag(&mut self, mut which: Value, tag: &str) -> Value {
        which["add"] = json!([tag]);
        self.ask("tag", &which)
    }

    /// Mail `id` comes, with what more its head has.
    fn write(&self, id: &str, more: &str) {
        let text = format!("Message-ID: <{id}@example.test>\r\n{more}From: A <a@example.test>\r\nSubject: {id}\r\n\r\nA blue bird.\r\n");
        std::fs::write(self.file(id), text).unwrap();
    }

    fn file(&self, id: &str) -> std::path::PathBuf {
        Path::new(self.dir.path()).join(format!("Inbox/cur/{id}:2,"))
    }

    /// Have the index take what changed in the Maildir.
    fn rescan(&mut self) {
        // Two changes within a tick of the clock leave the folder one time.
        self.scans += 1;
        let time = std::time::SystemTime::UNIX_EPOCH + std::time::Duration::from_secs(self.scans);
        std::fs::File::open(self.dir.path().join("Inbox/cur")).unwrap().set_modified(time).unwrap();
        self.handle.shared.write(|reply| super::WriteCmd::Configure { config: self.config(), reply }).unwrap();
        // That answers first and scans then: the next command waits for it.
        self.handle.shared.write(|reply| super::WriteCmd::SyncCommit { commit: crate::sync::store::SyncCommit::default(), reply }).unwrap();
    }

    fn config(&self) -> crate::model::MailConfig {
        crate::model::MailConfig { root: self.dir.path().to_string_lossy().into_owned(), ..Default::default() }
    }
}

/// `tag:inbox` is a list read straight from the index, `blue` one of its own.
#[test]
fn all_shown_is_the_mail_of_the_answer_and_not_what_came_since() {
    let mut mail = Mail::new();
    mail.rescan();
    for (query, tag) in [("tag:inbox", "a"), ("blue", "b")] {
        let answer = mail.answer(query);
        mail.write(&format!("late-{tag}"), "");
        mail.rescan();
        let shown = mail.count(query).as_i64().unwrap() - 1;
        assert_eq!(mail.tag(json!({"answer": answer}), tag)["result"], json!({"messages": shown}), "{query}");
        assert_eq!(mail.count(&format!("tag:{tag} and subject:late-{tag}")), 0);
    }
    mail.handle.stop();
}

/// A thread's row is of the messages it had: a reply that came since is not
/// archived with them.
#[test]
fn a_thread_of_the_answer_is_without_the_reply_that_came_since() {
    let mut mail = Mail::new();
    mail.rescan();
    let answer = mail.answer("blue");
    mail.write("reply", "In-Reply-To: <one@example.test>\r\n");
    mail.rescan();
    let thread = json!({"answer": answer, "change": "thread:\"<one@example.test>\""});
    assert_eq!(mail.tag(thread, "seen")["result"], json!({"messages": 1}));
    assert_eq!(mail.count("tag:seen and subject:reply"), 0);
    let now = mail.answer("blue");
    let thread = json!({"answer": now, "change": "thread:\"<one@example.test>\""});
    assert_eq!(mail.tag(thread, "seen")["result"], json!({"messages": 1}));
    mail.handle.stop();
}

/// The index gives the number of mail that went to mail that comes.
#[test]
fn mail_with_the_number_of_mail_that_went_is_not_of_the_answer() {
    let mut mail = Mail::new();
    mail.write("last", "");
    mail.rescan();
    let answer = mail.answer("blue");
    std::fs::remove_file(mail.file("last")).unwrap();
    mail.rescan();
    mail.write("other", "");
    mail.rescan();
    assert_eq!(mail.count("blue"), 2);
    assert_eq!(mail.tag(json!({"answer": answer}), "seen")["result"], json!({"messages": 1}));
    assert_eq!(mail.count("tag:seen and subject:other"), 0);
    mail.handle.stop();
}

#[test]
fn an_answer_not_kept_changes_nothing() {
    let mut mail = Mail::new();
    mail.rescan();
    let list = mail.ask("search", &json!({"query": "blue"}))["result"].clone();
    for _ in 0..super::answers::KEPT_OF_ONE {
        mail.ask("search", &json!({"query": "blue", "replace": list["search"]}));
    }
    let first = list["answer"].clone();
    for answer in [first, json!("0.1")] {
        let error = mail.tag(json!({"answer": answer}), "seen")["error"].clone();
        assert!(error["message"].as_str().unwrap().contains("nothing was changed"), "{error}");
    }
    assert_eq!(mail.count("tag:seen"), 0);
    mail.handle.stop();
}

/// A pass that fails can have committed what it does not tell of.
#[test]
fn an_index_read_anew_after_a_failed_pass_keeps_no_answer() {
    let mut mail = Mail::new();
    mail.rescan();
    let other = rusqlite::Connection::open(&mail.handle.shared.paths.index_path).unwrap();
    for (rule, id) in [("CREATE TRIGGER cut BEFORE INSERT ON dirs BEGIN SELECT RAISE(ABORT, 'cut'); END", "a"), ("DROP TRIGGER cut", "b")] {
        let answer = mail.answer("blue");
        other.execute_batch(rule).unwrap();
        mail.write(id, "");
        mail.rescan();
        let error = mail.tag(json!({"answer": answer}), "seen")["error"].clone();
        assert!(error["message"].as_str().is_some_and(|why| why.contains("nothing was changed")), "{id}: {error}");
    }
    assert_eq!(mail.count("tag:seen"), 0);
    let now = mail.answer("blue");
    assert_eq!(mail.tag(json!({"answer": now}), "seen")["result"], json!({"messages": 3}));
    mail.handle.stop();
}
