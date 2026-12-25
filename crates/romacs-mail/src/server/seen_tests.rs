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

    fn seen(&mut self, query: &str) -> Value {
        self.ask("search", &json!({"query": query}))["result"]["seen"].clone()
    }

    fn count(&mut self, query: &str) -> Value {
        self.ask("count", &json!({"query": query}))["result"]["count"].clone()
    }

    fn tag(&mut self, mut which: Value, tag: &str) -> Value {
        which["add"] = json!([tag]);
        self.ask("tag", &which)
    }

    /// Tagging all that `query` matches, as it was `seen`, is refused and changes nothing.
    fn refuses(&mut self, query: &str, seen: &Value) {
        let reply = self.tag(json!({"query": query, "shown": true, "seen": seen}), "refused");
        assert_eq!(reply["error"]["data"]["kind"], "changed", "{query}: {reply}");
        assert_eq!(self.count("tag:refused"), 0);
    }

    fn index(&self) -> rusqlite::Connection {
        rusqlite::Connection::open(&self.handle.shared.paths.index_path).unwrap()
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
fn all_shown_is_changed_only_while_nothing_came() {
    let mut mail = Mail::new();
    mail.rescan();
    for query in ["tag:inbox", "blue"] {
        let seen = mail.seen(query);
        mail.write(&query.replace(':', "-"), "");
        mail.rescan();
        mail.refuses(query, &seen);
        let now = json!({"query": query, "shown": true, "seen": mail.seen(query)});
        let count = mail.count(query);
        assert_eq!(mail.tag(now, query)["result"], json!({"messages": count}));
    }
    mail.handle.stop();
}

/// Another client can take one mail out of a list and put one in.
#[test]
fn as_many_other_mails_are_not_those_shown() {
    let mut mail = Mail::new();
    mail.write("two", "");
    mail.rescan();
    mail.tag(json!({"query": "subject:two"}), "listed");
    let seen = mail.seen("tag:listed");
    mail.ask("tag", &json!({"query": "subject:two", "remove": ["listed"]}));
    mail.tag(json!({"query": "subject:one"}), "listed");
    assert_eq!(mail.count("tag:listed"), 1);
    mail.refuses("tag:listed", &seen);
    mail.handle.stop();
}

#[test]
fn what_one_search_showed_is_not_all_mail() {
    let mut mail = Mail::new();
    mail.write("two", "");
    mail.rescan();
    let seen = mail.seen("subject:two");
    mail.refuses("*", &seen);
    mail.handle.stop();
}

#[test]
fn a_search_cut_to_its_newest_says_not_which_it_showed() {
    let mut mail = Mail::new();
    mail.write("two", "");
    mail.rescan();
    for (limit, all) in [(1, false), (2, true)] {
        let reply = mail.ask("search", &json!({"query": "blue", "limit": limit}));
        assert_eq!(reply["result"]["seen"].is_string(), all, "{reply}");
    }
    mail.handle.stop();
}

/// The number of a mail that went is another mail's before the daemon knows.
#[test]
fn a_number_that_is_another_mails_is_not_changed() {
    let mut mail = Mail::new();
    mail.rescan();
    let seen = mail.seen("blue");
    mail.index().execute("UPDATE messages SET name = 'other@example.test~' || substr(name, -32)", []).unwrap();
    mail.refuses("blue", &seen);
    mail.handle.stop();
}

/// A list's row has the names of its thread's messages.  A late mail that
/// answers two threads makes them one, which that row is not.
#[test]
fn a_row_changes_its_own_messages_when_threads_join() {
    let mut mail = Mail::new();
    mail.write("reply", "In-Reply-To: <one@example.test>\r\n");
    mail.write("two", "");
    mail.rescan();
    let list = mail.ask("search", &json!({"query": "subject:reply"}))["result"].clone();
    let (mails, from) = (list["mails"].as_str().unwrap(), list["from"].as_str().unwrap());
    let sql = format!("SELECT {mails} FROM {from} WHERE {}", list["where"].as_str().unwrap());
    let row: String = mail.index().query_row(&sql, [list["args"][0].as_i64()], |row| row.get(0)).unwrap();
    let names: Vec<String> = serde_json::from_str(&row).unwrap();
    mail.write("late", "References: <one@example.test> <two@example.test>\r\n");
    mail.rescan();
    assert_eq!(mail.count("*"), 1, "one thread now");
    let change = names.iter().map(|name| format!("id:\"{name}\"")).collect::<Vec<_>>().join(" or ");
    assert_eq!(mail.tag(json!({"change": change}), "row")["result"], json!({"messages": 2}));
    assert_eq!(mail.count("tag:row and (subject:two or subject:late)"), 0);
    mail.handle.stop();
}
