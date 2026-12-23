//! Mail goes by its name over the socket: numbers are dealt out anew when
//! the index is built again, or reused as mail comes and goes, and strangers
//! choose Message-IDs.

use romacs_mail::client::MailClient;
use romacs_mail::db::eval::Clock;
use romacs_mail::db::name::name;
use romacs_mail::db::schema::open_reader;
use romacs_mail::db::search::execute_count;
use romacs_mail::model::MailError;
use romacs_mail::server::{ServerHandle, ServerPaths, start_server};
use serde_json::{Value, json};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};
use tempfile::TempDir;

struct Mailbox {
    dir: TempDir,
    server: Option<ServerHandle>,
}

impl Mailbox {
    fn new() -> Self {
        let dir = tempfile::tempdir().expect("tempdir");
        std::fs::create_dir_all(dir.path().join("Mail/Inbox/cur")).expect("maildir");
        Self { dir, server: None }
    }

    fn file(&self, name: &str) -> PathBuf {
        self.dir.path().join(format!("Mail/Inbox/cur/{name}:2,"))
    }

    /// Deliver a mail; `head` is its Message-ID line and any others of its own.
    fn put(&self, name: &str, head: &str, subject: &str, body: &str) {
        let text = format!(
            "{head}From: Ann <ann@example.org>\r\nDate: Thu, 03 Dec 2026 10:00:00 +0000\r\nSubject: {subject}\r\n\r\n{body}\r\n"
        );
        std::fs::write(self.file(name), text).expect("deliver");
    }

    /// Start the daemon and wait for its index to hold `messages`.
    fn start(&mut self, messages: u64) -> MailClient {
        let at = |name: &str| self.dir.path().join(name);
        let paths = ServerPaths {
            index_path: at("index.sqlite"),
            socket_path: at("mail.sock"),
            tmp_dir: at("tmp"),
        };
        let socket = paths.socket_path.clone();
        self.server = start_server(paths).expect("start");
        let mut client = MailClient::connect(&socket).expect("connect");
        client.call("configure", &json!({"root": at("Mail")})).expect("configure");
        settle(&mut client, messages);
        client
    }

    /// Stop the daemon and lose its index.
    fn lose_index(&mut self) {
        self.server.take().expect("running").stop();
        for suffix in ["", "-wal", "-shm"] {
            let _ = std::fs::remove_file(self.dir.path().join(format!("index.sqlite{suffix}")));
        }
    }
}

impl Drop for Mailbox {
    fn drop(&mut self) {
        if let Some(server) = self.server.take() {
            server.stop();
        }
    }
}

fn settle(client: &mut MailClient, messages: u64) {
    let end = Instant::now() + Duration::from_secs(20);
    loop {
        let status = client.call("status", &json!({})).expect("status");
        let index = &status["index"];
        if index["messages"] == messages && index["indexing"].is_null() {
            return;
        }
        assert!(Instant::now() < end, "index never held {messages}: {index}");
        std::thread::sleep(Duration::from_millis(10));
    }
}

fn id_line(id: &str) -> String {
    format!("Message-ID: <{id}>\r\n")
}

/// The subjects of what `query` names.
fn tagged(client: &mut MailClient, tag: &str) -> Vec<String> {
    let mut out = Vec::new();
    for id in ["invoice@x", "private@x", "last@x", "new@x"] {
        let one = json!({"query": format!("id:\"{id}\" and tag:{tag}")});
        if client.call("count", &one).expect("count")["count"] == 1 {
            out.push(id.to_owned());
        }
    }
    out
}

fn message(client: &mut MailClient, id: &str) -> Value {
    client.call("show", &json!({"message": id})).expect("show")["messages"][0].clone()
}

#[test]
fn a_thread_named_by_message_id_is_the_same_mail_in_a_rebuilt_index() {
    let mut mail = Mailbox::new();
    mail.put("9", &id_line("invoice@x"), "Invoice", "pay");
    let mut client = mail.start(1);
    let before = client.call("show", &json!({"thread": 1})).expect("show")["messages"][0].clone();
    assert_eq!(before["message_id"], "invoice@x");
    for n in 0..8 {
        mail.put(&n.to_string(), &id_line(&format!("other{n}@x")), "Other", "text");
    }
    mail.put("8", &id_line("private@x"), "Private", "secret");
    mail.lose_index();

    let mut client = mail.start(10);
    client.call("client", &json!({})).expect("client");
    client
        .call("tag", &json!({"query": "thread:\"<invoice@x>\"", "add": ["done"]}))
        .expect("tag");
    assert_eq!(tagged(&mut client, "done"), ["invoice@x"]);
    assert_eq!(client.call("count", &json!({"query": "tag:done"})).expect("count")["count"], 1);
    assert_eq!(message(&mut client, "invoice@x")["subject"], "Invoice");
    let thread = client.call("show", &json!({"thread": "invoice@x"})).expect("show");
    assert_eq!(thread["messages"][0]["subject"], "Invoice");
}

#[test]
fn numbers_are_refused_on_a_connection_that_names_mail() {
    let mut mail = Mailbox::new();
    mail.put("1", &id_line("invoice@x"), "Invoice", "pay");
    let mut client = mail.start(1);
    // An editor of before still reads by numbers.
    assert_eq!(client.call("count", &json!({"query": "thread:1"})).expect("count")["count"], 1);
    client.call("client", &json!({})).expect("client");
    for (method, params) in [
        ("tag", json!({"query": "thread:1", "add": ["done"]})),
        ("tag", json!({"query": "tag:x or not (from:ann -thread:1)", "add": ["done"]})),
        ("count", json!({"query": "thread:\"1\""})),
        ("search", json!({"query": "thread:1"})),
        ("show", json!({"thread": 1})),
        ("show", json!({"message": 1})),
        ("part", json!({"message": 1, "part": 1})),
        ("html", json!({"message": 1})),
        ("tree", json!({"thread": 1})),
        ("tree", json!({"thread": "invoice@x", "query": "thread:1"})),
        ("filter", json!({"thread": 1, "words": ["pay"]})),
    ] {
        match client.call(method, &params) {
            Err(MailError::Invalid(why)) => assert!(why.contains("its name"), "{method}: {why}"),
            other => panic!("{method} {params} answered {other:?}"),
        }
    }
    assert_eq!(tagged(&mut client, "done"), [""; 0]);
}

/// It shows the mail of an index that is gone, and its key was pressed before
/// it reads the new one.
#[test]
fn an_editor_of_before_changes_no_mail_by_a_number() {
    let mut mail = Mailbox::new();
    mail.put("1", &id_line("invoice@x"), "Invoice", "pay");
    drop(mail.start(1));
    mail.lose_index();
    std::fs::remove_file(mail.file("1")).expect("remove");
    mail.put("0", &id_line("private@x"), "Private", "secret");
    drop(mail.start(1));
    mail.server.take().expect("running").stop();
    mail.put("1", &id_line("invoice@x"), "Invoice", "pay");
    let mut client = mail.start(2);
    let shown = client.call("show", &json!({"thread": 1})).expect("a read")["messages"][0]["subject"].clone();
    assert_eq!(shown, "Private", "the number is another mail's");
    for params in [
        json!({"query": "thread:1", "add": ["done"]}),
        json!({"query": "tag:x or not (from:ann -thread:1)", "add": ["done"]}),
        json!({"change": "thread:1", "add": ["done"]}),
    ] {
        assert!(matches!(client.call("tag", &params), Err(MailError::Invalid(_))), "{params}");
    }
    assert_eq!(tagged(&mut client, "done"), [""; 0]);
    client.call("tag", &json!({"query": "id:invoice@x", "add": ["done"]})).expect("by its Message-ID");
    assert_eq!(tagged(&mut client, "done"), ["invoice@x"]);
}

#[test]
fn a_number_given_to_newer_mail_never_reaches_it() {
    let mut mail = Mailbox::new();
    mail.put("1", &id_line("invoice@x"), "Invoice", "pay");
    mail.put("2", &id_line("private@x"), "Private", "secret");
    let mut client = mail.start(2);
    mail.put("3", &id_line("last@x"), "Last", "pay");
    client.call("sync", &json!({})).expect("sync");
    settle(&mut client, 3);
    let last = message(&mut client, "last@x")["id"].clone();
    std::fs::remove_file(mail.file("3")).expect("remove");
    client.call("sync", &json!({})).expect("sync");
    settle(&mut client, 2);
    mail.put("4", &id_line("new@x"), "New", "secret");
    client.call("sync", &json!({})).expect("sync");
    settle(&mut client, 3);
    assert_eq!(message(&mut client, "new@x")["id"], last, "the number is reused");

    client.call("client", &json!({})).expect("client");
    client.call("tag", &json!({"query": "thread:\"<last@x>\"", "add": ["done"]})).expect("tag");
    client.call("tag", &json!({"query": "id:\"<last@x>\"", "add": ["done"]})).expect("tag");
    assert_eq!(tagged(&mut client, "done"), [""; 0]);
    for params in [json!({"message": "last@x"}), json!({"thread": "last@x"})] {
        assert!(matches!(client.call("show", &params), Err(MailError::NotFound(_))));
    }
}

#[test]
fn a_thread_is_found_by_any_of_its_messages_there_still_are() {
    let mut mail = Mailbox::new();
    mail.put("1", &id_line("invoice@x"), "Invoice", "pay");
    mail.put("2", "Message-ID: <private@x>\r\nIn-Reply-To: <invoice@x>\r\n", "Re: Invoice", "paid");
    let mut client = mail.start(2);
    std::fs::remove_file(mail.file("1")).expect("remove");
    client.call("sync", &json!({})).expect("sync");
    settle(&mut client, 1);
    client.call("client", &json!({})).expect("client");
    let names = json!({"thread": ["invoice@x", "private@x"], "words": ["paid"]});
    for method in ["show", "tree", "filter"] {
        let found = client.call(method, &names).expect(method);
        let list = ["messages", "rows", "matches"].iter().find_map(|k| found[k].as_array()).expect("list");
        assert!(list[0]["mail"].as_str().expect("mail").starts_with("private@x~"), "{method}");
    }
    for thread in [json!(["invoice@x"]), json!([]), json!([1]), json!(["invoice@x", 1])] {
        assert!(client.call("show", &json!({"thread": thread})).is_err());
    }
}

/// Message-IDs are what strangers wrote: each names its own mail only.
#[test]
fn any_message_id_names_exactly_its_mail_also_after_a_rebuild() {
    let heads = [
        ("plain", "Message-ID: <plain@x>\r\n"),
        ("query", "Message-ID: <a b\" or tag:inbox or \"@x>\r\n"),
        ("sql", "Message-ID: <x' OR '1'='1@x>\r\n"),
        ("slash", "Message-ID: <back\\slash\\@x>\r\n"),
        ("angles", "Message-ID: <x<y>z@x>\r\n"),
        ("lead", "Message-ID: <<lead@x>\r\n"),
        ("paren", "Message-ID: <a)(b@x>\r\n"),
        ("digits", "Message-ID: <1>\r\n"),
        ("bare", "Message-ID: bare@x\r\n"),
        ("absent", ""),
        ("empty", "Message-ID: \r\n"),
        ("brackets", "Message-ID: <>\r\n"),
    ];
    let mut mail = Mailbox::new();
    for (name, head) in heads {
        mail.put(name, head, name, "text");
    }
    let count = heads.len() as u64;
    let names = |client: &mut MailClient| -> Vec<(String, String)> {
        heads
            .iter()
            .map(|(subject, _)| {
                let found = (1..=count)
                    .map(|n| client.call("show", &json!({"message": n})).expect("show")["messages"][0].clone())
                    .find(|m| m["subject"] == *subject)
                    .expect("indexed");
                ((*subject).to_owned(), found["mail"].as_str().expect("id").to_owned())
            })
            .collect()
    };
    let first = names(&mut mail.start(count));
    mail.lose_index();
    let mut client = mail.start(count);
    assert_eq!(names(&mut client), first, "the same names after a rebuild");

    let index = open_reader(&mail.dir.path().join("index.sqlite")).expect("index");
    client.call("client", &json!({})).expect("client");
    for (subject, id) in &first {
        assert_eq!(message(&mut client, id)["subject"], *subject);
        let quoted = id.replace('\\', "\\\\").replace('"', "\\\"");
        for term in ["id", "thread"] {
            let tag = format!("{term}-{subject}");
            let edit = json!({"query": format!("{term}:\"{quoted}\""), "add": [&tag]});
            assert_eq!(client.call("tag", &edit).expect("tag")["messages"], 1, "{edit}");
            let query = edit["query"].as_str().expect("query");
            let clock = Clock { now: 1_800_000_000, utc_offset: 0 };
            assert_eq!(execute_count(&index, None, query, clock).expect("count"), 1, "SQL alone: {query}");
            let tags = message(&mut client, id)["tags"].clone();
            assert!(tags.as_array().expect("tags").contains(&json!(tag)), "{id}: {tags}");
        }
    }
}

#[test]
fn a_part_is_of_the_file_that_was_shown() {
    let attached = |name: &str, text: &str| {
        format!(
            "Message-ID: <invoice@x>\r\nMIME-Version: 1.0\r\nContent-Type: multipart/mixed; boundary=B\r\nFrom: Ann <ann@example.org>\r\nSubject: {name}\r\n\r\n--B\r\nContent-Type: text/html\r\n\r\n<p>{text}</p>\r\n--B\r\nContent-Type: text/plain\r\nContent-Disposition: attachment; filename=a.txt\r\n\r\n{text}\r\n--B--\r\n"
        )
    };
    let mut mail = Mailbox::new();
    std::fs::write(mail.file("1"), attached("Invoice", "real")).expect("deliver");
    let mut client = mail.start(1);
    client.call("client", &json!({})).expect("client");
    let digest = message(&mut client, "invoice@x")["digest"].clone();
    assert!(digest.is_string());
    let read = |client: &mut MailClient, method: &str| {
        let params = json!({"message": "invoice@x", "part": 1, "digest": digest});
        client
            .call(method, &params)
            .map(|r| std::fs::read_to_string(Path::new(r["path"].as_str().expect("path"))).expect("read"))
    };
    // Another mail takes the same Message-ID, and the first loses its file.
    std::fs::write(mail.file("0"), attached("Hostile", "evil")).expect("deliver");
    client.call("sync", &json!({})).expect("sync");
    settle(&mut client, 1);
    for method in ["part", "html"] {
        let text = read(&mut client, method).expect(method);
        assert!(text.contains("real") && !text.contains("evil"), "{text}");
    }
    std::fs::remove_file(mail.file("1")).expect("remove");
    for method in ["part", "html"] {
        assert!(matches!(read(&mut client, method), Err(MailError::NotFound(_))), "{method}");
    }
}

const ANN: &str = "ann@example.org";
const EVE: &str = "eve@example.net";

/// Deliver a mail `<one@example.org>` whose sender is `who`.
fn put_one(mail: &Mailbox, file: &str, who: &str) {
    let text = format!("Message-ID: <one@example.org>\r\nFrom: {who}\r\nTo: to-{who}\r\nDate: Thu, 03 Dec 2026 10:00:00 +0000\r\nSubject: By {who}\r\n\r\nText of {who}\r\n");
    std::fs::write(mail.file(file), text).expect("deliver");
}

/// The name of that mail.
fn one_of(who: &str) -> String {
    name("one@example.org", who, Some(1_796_292_000))
}

/// Who sent the mail `one`, by each way there is to see it.
fn senders(client: &mut MailClient, one: &str) -> Vec<String> {
    let mut said = Vec::new();
    let tree = client.call("tree", &json!({"thread": one})).expect("tree");
    let row = tree["rows"].as_array().expect("rows").iter().find(|row| row["mail"] == one).expect("row").clone();
    said.push(row["from"].as_str().expect("from").to_owned());
    for who in [ANN, EVE] {
        for term in [format!("from:{who}"), who[..3].to_owned()] {
            let query = json!({"query": format!("id:\"{one}\" and {term}")});
            if client.call("count", &query).expect("count")["count"] == 1 {
                said.push(who.to_owned());
            }
        }
        // These read the file, not the row.
        let words = json!({"thread": one, "words": ["text", "of", who]});
        let found = client.call("filter", &words).expect("filter")["matches"].clone();
        if found.as_array().expect("matches").iter().any(|m| m["mail"] == one && m["snippet"].is_string()) {
            said.push(who.to_owned());
        }
    }
    let show = message(client, one);
    said.push(show["from"].as_str().expect("from").to_owned());
    said.push(show["body"].as_str().expect("body").trim().trim_start_matches("Text of ").to_owned());
    let raw = std::fs::read_to_string(show["path"].as_str().expect("path")).expect("read");
    said.push(raw.lines().find_map(|line| line.strip_prefix("From: ")).expect("From").to_owned());
    said
}

/// Two mails with one Message-ID, whichever came first, and whichever has
/// its file first among those of the ID.
#[test]
fn two_mails_with_one_message_id_are_two_everywhere() {
    for at_once in [false, true] {
        for (ann, eve) in [("1", "2"), ("2", "1")] {
            let mut mail = Mailbox::new();
            put_one(&mail, ann, ANN);
            if at_once {
                put_one(&mail, eve, EVE);
            }
            let mut client = mail.start(if at_once { 2 } else { 1 });
            client.call("client", &json!({})).expect("client");
            put_one(&mail, eve, EVE);
            rescanned(&mail, &mut client, 2);
            for who in [ANN, EVE] {
                assert_eq!(senders(&mut client, &one_of(who)), vec![who; 7], "{at_once} {ann} {eve}");
            }
            let thread = client.call("show", &json!({"thread": one_of(EVE)})).expect("show");
            assert_eq!(thread["messages"].as_array().expect("messages").len(), 2, "one thread");

            // What happens to one is not the other's.
            let edit = json!({"query": format!("id:\"{}\"", one_of(EVE)), "add": ["deleted"]});
            assert_eq!(client.call("tag", &edit).expect("tag")["messages"], 1);
            assert!(mail.file(ann).exists() && !mail.file(eve).exists());
            assert_eq!(message(&mut client, &one_of(ANN))["tags"], json!(["inbox", "unread"]));
            let trashed = PathBuf::from(message(&mut client, &one_of(EVE))["path"].as_str().expect("path"));
            std::fs::remove_file(trashed).expect("remove");
            rescanned(&mail, &mut client, 1);
            assert_eq!(senders(&mut client, &one_of(ANN)), vec![ANN; 7]);
            assert!(matches!(client.call("show", &json!({"message": one_of(EVE)})), Err(MailError::NotFound(_))));
        }
    }
}

/// A plain Message-ID, as a draft or a saved search of before has it, is the
/// mail when one has it, and else no mail is picked for the user.
#[test]
fn a_message_id_several_mails_have_changes_none() {
    let mut mail = Mailbox::new();
    put_one(&mail, "1", ANN);
    let mut client = mail.start(1);
    client.call("client", &json!({})).expect("client");
    let edit = |tag: &str| json!({"query": "tag:none or id:\"<one@example.org>\"", "add": [tag]});
    assert_eq!(client.call("tag", &edit("first")).expect("tag")["messages"], 1);
    assert_eq!(message(&mut client, "one@example.org")["mail"], one_of(ANN));

    put_one(&mail, "2", EVE);
    rescanned(&mail, &mut client, 2);
    for (method, params) in [("tag", edit("second")), ("show", json!({"message": "one@example.org"}))] {
        match client.call(method, &params) {
            Err(MailError::Invalid(why)) => assert!([ANN, EVE].iter().all(|who| why.contains(&one_of(who))), "{why}"),
            other => panic!("{method} answered {other:?}"),
        }
    }
    let count = |client: &mut MailClient, query: &str| client.call("count", &json!({"query": query})).expect("count")["count"].clone();
    assert_eq!((count(&mut client, "tag:first"), count(&mut client, "tag:second")), (json!(1), json!(0)));
    let thread = client.call("show", &json!({"thread": "one@example.org"})).expect("show");
    assert_eq!(thread["messages"].as_array().expect("messages").len(), 2);
}

/// Whoever writes a Message-ID can make it the name of another's mail.  Bare
/// that is the other's still, and in brackets the stranger's alone.
#[test]
fn a_message_id_that_is_another_mails_name_blocks_and_reaches_neither() {
    let mut mail = Mailbox::new();
    put_one(&mail, "1", ANN);
    let mut client = mail.start(1);
    client.call("client", &json!({})).expect("client");
    let anns = one_of(ANN);
    let bracketed = format!("<{anns}>");
    mail.put("2", &id_line(&anns), "Stranger", "text");
    rescanned(&mail, &mut client, 2);
    let strangers = name(&anns, ANN, Some(1_796_292_000));
    for (text, whose) in [(&anns, &anns), (&bracketed, &strangers), (&strangers, &strangers)] {
        assert_eq!(message(&mut client, text)["mail"], **whose);
        for (method, list) in [("show", "messages"), ("tree", "rows")] {
            let thread = client.call(method, &json!({"thread": text})).expect(method);
            assert_eq!((&thread[list][0]["mail"], thread[list].as_array().map(Vec::len)), (&json!(whose), Some(1)), "{method} {text}");
        }
        for term in ["id", "thread"] {
            let query = format!("{term}:\"{text}\"");
            let changed = client.call("tag", &json!({"query": query, "add": ["mark"]})).expect("tag");
            assert_eq!((&changed["messages"], message(&mut client, whose)["tags"].to_string().contains("mark")), (&json!(1), true), "{query}");
            assert_eq!(client.call("count", &json!({"query": format!("{query} and tag:mark")})).expect("count")["count"], 1, "{query}");
            client.call("tag", &json!({"query": query, "remove": ["mark"]})).expect("tag");
        }
    }
    // Nor is the stranger's taken for Ann's when hers is gone.
    std::fs::remove_file(mail.file("1")).expect("remove");
    rescanned(&mail, &mut client, 1);
    assert!(matches!(client.call("show", &json!({"message": anns})), Err(MailError::NotFound(_))));
    assert_eq!(message(&mut client, &bracketed)["mail"], strangers);
}

/// A sender is all its address: what a name or a quoted part looks like is not.
#[test]
fn a_name_that_looks_like_an_address_is_no_sender() {
    let mut mail = Mailbox::new();
    put_one(&mail, "1", ANN);
    put_one(&mail, "2", "\"ann@example.org,\" <\"a b\"@evil.example>");
    let mut client = mail.start(2);
    assert_eq!(client.call("count", &json!({"query": "id:one@example.org"})).expect("count")["count"], 1);
}

/// A copy a mailing list sent, or one in another folder, is no other mail.
#[test]
fn copies_of_a_mail_are_one() {
    let mut mail = Mailbox::new();
    put_one(&mail, "1", ANN);
    let sent = std::fs::read_to_string(mail.file("1")).expect("read");
    let listed = sent.replace("Subject: ", "Subject: [list] ").replace("From: ann@example.org", "From: \"Doe, Ann\" <Ann@Example.ORG>")
        .replace("10:00:00 +0000", "12:00:00 +0200") + "--\r\nlist footer\r\n";
    std::fs::write(mail.file("2"), listed).expect("deliver");
    let mut client = mail.start(1);
    client.call("tag", &json!({"query": "id:one@example.org", "add": ["deleted"]})).expect("tag");
    assert!(!mail.file("1").exists() && !mail.file("2").exists(), "both have the flag");
}

/// Have the daemon see the files there are, and one more that says it did.
fn rescanned(mail: &Mailbox, client: &mut MailClient, messages: u64) {
    std::fs::write(mail.file("seen"), "Message-ID: <seen@example.org>\r\nFrom: s@example.org\r\n\r\nseen\r\n").expect("deliver");
    client.call("configure", &json!({"root": mail.dir.path().join("Mail")})).expect("configure");
    let end = Instant::now() + Duration::from_secs(20);
    while client.call("count", &json!({"query": "id:seen@example.org"})).expect("count")["count"] != 1 {
        assert!(Instant::now() < end, "the scan never came");
        std::thread::sleep(Duration::from_millis(10));
    }
    std::fs::remove_file(mail.file("seen")).expect("remove");
    client.call("configure", &json!({"root": mail.dir.path().join("Mail")})).expect("configure");
    settle(client, messages);
}

/// A mailbox with one mail that has an attachment and its text too long for a
/// reply, `tmp` being a directory the user has as well.
fn with_files() -> (Mailbox, PathBuf) {
    let mail = Mailbox::new();
    let head = format!("{}Content-Type: multipart/mixed; boundary=B\r\n", id_line("one@example.org"));
    let long = "long line of text\r\n".repeat(20_000);
    mail.put("1", &head, "Files", &format!("--B\r\nContent-Type: text/plain\r\n\r\n{long}\r\n--B\r\nContent-Type: text/plain; name=notes.org\r\nContent-Disposition: attachment; filename=notes.org\r\n\r\nnotes\r\n--B--"));
    let tmp = mail.dir.path().join("tmp");
    std::fs::create_dir_all(&tmp).expect("mkdir");
    (mail, tmp)
}

/// The files below `dir` whose names start with `stem`.
fn files_below(dir: &Path, stem: &str) -> Vec<PathBuf> {
    let mut found = Vec::new();
    for entry in std::fs::read_dir(dir).into_iter().flatten().map(|e| e.expect("entry")) {
        if entry.file_type().expect("type").is_dir() {
            found.extend(files_below(&entry.path(), stem));
        } else if entry.file_name().to_string_lossy().starts_with(stem) {
            found.push(entry.path());
        }
    }
    found
}

fn make_old(path: &Path) {
    let old = std::time::SystemTime::now() - Duration::from_hours(8 * 24);
    std::fs::File::options().write(true).open(path).expect("open").set_modified(old).expect("date");
}

/// The daemon's directory for its files, as an attachment says it.
fn made_dir(client: &mut MailClient) -> PathBuf {
    let part = client.call("part", &json!({"message": "one@example.org", "part": 1})).expect("part");
    Path::new(part["path"].as_str().expect("path")).parent().expect("parent").to_owned()
}

#[test]
fn a_daemon_removes_only_files_it_wrote() {
    use std::os::unix::fs::PermissionsExt;
    let (mut mail, tmp) = with_files();
    for name in ["part-notes.org", "body-1.txt"] {
        std::fs::write(tmp.join(name), "the user's").expect("write");
        make_old(&tmp.join(name));
    }
    let mut client = mail.start(1);
    message(&mut client, "one@example.org");
    let dir = made_dir(&mut client);
    let (old, new) = (files_below(&dir, "body-"), files_below(&dir, "part-"));
    assert_eq!((old.len(), new.len()), (1, 1));
    assert_ne!(dir, tmp);
    assert_eq!(std::fs::metadata(&dir).expect("meta").permissions().mode() & 0o777, 0o700);
    make_old(&old[0]);
    let kept = mail.dir.path().join("kept.txt");
    std::fs::write(&kept, "kept").expect("write");
    make_old(&kept);
    std::os::unix::fs::symlink(&kept, dir.join("part-link")).expect("symlink");
    drop(client);
    mail.server.take().expect("running").stop();

    drop(mail.start(1));
    assert!(tmp.join("part-notes.org").exists() && tmp.join("body-1.txt").exists());
    assert!(!old[0].exists() && new[0].exists() && kept.exists());
}

/// A directory the daemon did not make is neither written to nor cleaned.
#[test]
fn a_directory_that_is_not_the_daemons_is_refused() {
    use std::os::unix::fs::PermissionsExt;
    for made_by_other in ["link", "open to all"] {
        let (mut mail, tmp) = with_files();
        let dir = made_dir(&mut mail.start(1));
        mail.server.take().expect("running").stop();
        std::fs::remove_dir_all(&dir).expect("remove");
        let theirs = if made_by_other == "link" { tmp.join("theirs") } else { dir.clone() };
        std::fs::create_dir(&theirs).expect("mkdir");
        if made_by_other == "link" {
            std::fs::set_permissions(&theirs, std::fs::Permissions::from_mode(0o700)).expect("chmod");
            std::os::unix::fs::symlink(&theirs, &dir).expect("symlink");
        } else {
            std::fs::set_permissions(&theirs, std::fs::Permissions::from_mode(0o755)).expect("chmod");
        }
        std::fs::write(theirs.join("part-notes.org"), "theirs").expect("write");
        make_old(&theirs.join("part-notes.org"));

        let mut client = mail.start(1);
        assert!(client.call("part", &json!({"message": "one@example.org", "part": 1})).is_err(), "{made_by_other}");
        assert_eq!(files_below(&theirs, "").len(), 1, "{made_by_other}");
    }
}

/// Opening a message whose file cannot be read asks for nothing more: a mail
/// that came since stays unseen until the next scan.
#[test]
fn a_file_that_cannot_be_read_is_not_looked_for() {
    use std::os::unix::fs::PermissionsExt;
    let mut mail = Mailbox::new();
    put_one(&mail, "1", "ann@example.org");
    let mut client = mail.start(1);
    std::fs::set_permissions(mail.file("1"), std::fs::Permissions::from_mode(0o000)).expect("chmod");
    put_one(&mail, "2", "ann@example.org");
    mail.put("3", &id_line("new@x"), "New", "text");
    std::fs::remove_file(mail.file("2")).expect("remove");
    for _ in 0..2 {
        let shown = message(&mut client, "one@example.org");
        assert_eq!((&shown["from"], &shown["body"]), (&json!("ann@example.org"), &json!("")));
    }
    assert_eq!(client.call("count", &json!({"query": "id:new@x"})).expect("count")["count"], 0);
}

/// A mail that comes as another goes has its number, in the same thread.
#[test]
fn words_are_looked_for_in_the_mail_that_is_there() {
    let mut mail = Mailbox::new();
    let reply = |id: &str| format!("{}In-Reply-To: <invoice@x>\r\n", id_line(id));
    mail.put("1", &id_line("invoice@x"), "Invoice", "pay");
    let mut client = mail.start(1);
    mail.put("2", &reply("last@x"), "Last", "goneword");
    client.call("sync", &json!({})).expect("sync");
    settle(&mut client, 2);
    let mut matches = |word: &str| client.call("filter", &json!({"thread": "invoice@x", "words": [word]})).expect("filter")["matches"].as_array().expect("matches").len();
    assert_eq!((matches("goneword"), matches("newword")), (1, 0));
    std::fs::remove_file(mail.file("2")).expect("remove");
    let mut other = MailClient::connect(&mail.dir.path().join("mail.sock")).expect("connect");
    other.call("sync", &json!({})).expect("sync");
    settle(&mut other, 1);
    mail.put("3", &reply("new@x"), "New", "newword");
    other.call("sync", &json!({})).expect("sync");
    settle(&mut other, 2);
    assert_eq!((matches("goneword"), matches("newword")), (0, 1));
}

/// The name of a part is a stranger's, and no longer than a file's can be.
#[test]
fn an_attachment_with_a_long_name_opens() {
    let mut mail = Mailbox::new();
    let name = format!("{}.pdf", "long".repeat(100));
    let head = format!("{}MIME-Version: 1.0\r\nContent-Type: application/pdf\r\nContent-Disposition: attachment; filename=\"{name}\"\r\n", id_line("invoice@x"));
    mail.put("1", &head, "Invoice", "pay");
    let mut client = mail.start(1);
    let part = client.call("part", &json!({"message": "invoice@x", "part": 1})).expect("part");
    let path = PathBuf::from(part["path"].as_str().expect("path"));
    assert!(path.is_file() && path.extension().is_some_and(|ext| ext == "pdf"), "{path:?}");
}
