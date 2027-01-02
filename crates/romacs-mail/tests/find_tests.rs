//! Finding mail the ways a person does: a partial name, `from: to: tag:`
//! together, the line that shows why a thread matched, the messages of a
//! thread a query or typed words keep, and people for completion.

use romacs_mail::db::addresses::Book;
use romacs_mail::db::eval::Clock;
use romacs_mail::db::fast_index::{FastIndex, ThreadFacts};
use romacs_mail::db::hits::{thread_hits, thread_matches};
use romacs_mail::db::index::index_maildir;
use romacs_mail::db::name::message_id;
use romacs_mail::db::schema::{open_reader, open_writer};
use romacs_mail::db::search::{execute_count, execute_search, read_thread_page};
use crate::names_tests::sqlite_steps;
use crate::support::apply_tags;
use romacs_mail::db::thread_text;
use romacs_mail::model::MailConfig;
use romacs_mail::query::parser::parse_query;
use rusqlite::Connection;
use std::io::Write;
use std::sync::{Arc, RwLock};
use std::time::Duration;
use tempfile::TempDir;

const NOW: Clock = Clock { now: 1_800_000_000, utc_offset: 0 };

fn message(from: &str, to: &str, id: &str, reply_to: Option<&str>, date: &str, subject: &str, body: &str) -> String {
    let refs = reply_to.map_or(String::new(), |r| format!("In-Reply-To: <{r}>\r\nReferences: <{r}>\r\n"));
    format!("From: {from}\r\nTo: {to}\r\nMessage-ID: <{id}>\r\n{refs}Date: {date}\r\nSubject: {subject}\r\n\r\n{body}")
}

/// A Maildir of two threads, indexed: Ann's question and Bob's answer
/// quoting it; Carl Kamensky's lunch note.
fn fixture() -> (TempDir, Connection) {
    let mails = [
        message("Ann Example <ann@example.org>", "devel@example.org", "q1@example.org", None,
                "Mon, 01 Dec 2025 10:00:00 +0000", "Which library for lists",
                "Hi all,\n\nI would use dash.el for threading macros.\n"),
        message("Bob Example <bob@example.org>", "devel@example.org", "a1@example.org", Some("q1@example.org"),
                "Mon, 01 Dec 2025 11:00:00 +0000", "Re: Which library for lists",
                "Ann Example writes:\n\n> I would use dash.el for threading macros.\n\nSeq is in core, no dash needed... seq-filter does it.\n"),
        message("Carl Kamensky <carl@example.org>", "bob@example.org", "l1@example.org", None,
                "Tue, 02 Dec 2025 12:00:00 +0000", "Lunch", "Pizza at noon?\n"),
    ];
    indexed(mails)
}

fn indexed(mails: impl IntoIterator<Item = String>) -> (TempDir, Connection) {
    let dir = TempDir::new().unwrap();
    let cur = dir.path().join("mail/Inbox/cur");
    std::fs::create_dir_all(&cur).unwrap();
    for (i, mail) in mails.into_iter().enumerate() {
        std::fs::write(cur.join(format!("{i}.eml:2,")), mail).unwrap();
    }
    let cfg = MailConfig {
        root: dir.path().join("mail").to_string_lossy().into_owned(),
        ignore: Vec::new(),
        readonly: false,
        accounts: Vec::new(),
        extra: serde_json::Map::new(),
    };
    let mut conn = open_writer(&dir.path().join("index.sqlite")).unwrap();
    index_maildir(&mut conn, &cfg, |_, _| {}).unwrap();
    (dir, conn)
}

fn id_of(conn: &Connection, mid: &str) -> i64 {
    conn.query_row("SELECT id FROM messages WHERE message_id = ?1", [mid], |r| r.get(0)).unwrap()
}

fn thread_of(conn: &Connection, mid: &str) -> i64 {
    conn.query_row("SELECT thread_id FROM messages WHERE message_id = ?1", [mid], |r| r.get(0)).unwrap()
}

#[test]
fn partial_names_and_composite_queries() {
    let (_dir, mut conn) = fixture();
    let fi = FastIndex::load(&conn).unwrap();
    let count = |q: &str| execute_count(&conn, &fi, q, NOW).unwrap();
    assert_eq!(count("from:kamen"), 1, "a partial name finds its person");
    assert_eq!(count("from:carl@example.org"), 1);
    assert_eq!(count("from:ka"), 0, "two letters are no prefix");
    assert_eq!(count("from:ann to:devel"), 1);
    assert_eq!(count("from:bob to:devel tag:inbox"), 1);
    assert_eq!(count("from:bob to:devel not tag:inbox"), 0);
    assert_eq!(count("dash date:2025-12-01..2025-12-01"), 1);
    assert_eq!(count("tag:inbox or from:kamen"), 2);

    let live = execute_search(&mut conn, &fi, "tag:inbox and example", NOW, 7, Some(1)).unwrap();
    assert_eq!((live.total, live.search), (Some(2), Some(7)));
    let rows: i64 = conn.query_row("SELECT COUNT(*) FROM search_results WHERE search_id = 7", [], |r| r.get(0)).unwrap();
    assert_eq!(rows, 1, "a limited search keeps only the newest threads");
    let full = execute_search(&mut conn, &fi, "dash or pizza", NOW, 8, None).unwrap();
    assert_eq!((full.total, full.terms.clone()), (Some(2), vec!["dash".to_owned(), "pizza".to_owned()]));
}

/// A list narrowed by a filter is asked for `BASE FILTER`, each side in
/// brackets unless it is plain terms alone (`romacs-mail-find-combine-query`):
/// that is the same mail, words and tags of a thread in one message or in two.
/// What is glued together here is cut by the daemon alone.
#[test]
fn brackets_round_all_but_plain_terms_say_nothing() {
    let (_dir, mut conn) = fixture();
    let fi = FastIndex::load(&conn).unwrap();
    let mut found = |query: &str| {
        let reply = execute_search(&mut conn, &fi, query, NOW, 7, None).map_err(|err| err.to_string())?;
        let threads = read_thread_page(&conn, &reply, 100).unwrap().iter().map(|row| row.id).collect::<Vec<_>>();
        Ok::<_, String>((threads, reply.seen, reply.terms))
    };
    let plain = ["tag:inbox", "from:ann", "example", "threading dash", "-tag:inbox", "thread*", "from:ann* to:bob*", "FROM:ann@example.org dash.el"];
    let mut sides = plain.map(str::to_owned).to_vec();
    sides.extend(["not threading", "\"dash\"", "from:(ann or bob)", "pizza or threading", "*"].map(|side| format!("({side})")));
    for key in ["from:", "to:", "-from:", ""] {
        for glued in ["\"ann\"*or pizza", "\"ann\"or pizza", "\"ann\"* or pizza", "\"ann\"-tag:inbox", "\"ann\"\"bob\"or pizza"] {
            sides.push(format!("({key}{glued})"));
        }
    }
    for base in &sides {
        for filter in &sides {
            assert_eq!(found(&format!("{base} {filter}")), found(&format!("({base}) and ({filter})")), "{base} | {filter}");
        }
    }
}

fn mailbox_fixture() -> (TempDir, Connection, Vec<i64>) {
    let people = [
        ("Alice <Alice@Example.org>", "bob@example.org"),
        ("Alice Example Org <john@unrelated.test>", "someone@alice.example\r\nCc: org@other.test"),
        ("alice@example.org.uk", "other@example.org, Alice <alice@example.org>"),
        ("alice-example@org.test", "nobody@example.org\r\nCc: Alice <ALICE@example.org>"),
        ("al+ice@example.org", "alice@example.org.uk"),
        ("al-ice@example.org", "\"alice@example.org, Example\" <bob@example.org>"),
        ("alice@host", "alice@host.uk"),
        ("sales*vip@example.org", "bob@example.org"),
        ("sales-vip@example.org", "bob@example.org"),
        ("\"ann@example.org,\" <\"a b\"@evil.example>", "bob@example.org"),
        ("a-b@evil.example", "bob@example.org"),
        ("Someone <\"a@b\"@evil.example>", "bob@example.org"),
        ("John <john@unrelated.test>", "bob@example.org"),
        ("Alice Example Org <john@unrelated.test.uk>", "bob@example.org"),
        ("Alice Example Org <john-unrelated@test.test>", "bob@example.org"),
        (r#"Ann <"a<"@example.org>"#, "bob@example.org"),
    ];
    let (dir, conn) = indexed(people.into_iter().enumerate().map(|(i, (from, to))| {
        let id = format!("m{i}@test.org");
        message(from, to, &id, None, "Mon, 01 Dec 2025 10:00:00 +0000", &id, "hello")
    }));
    let ids = (0..people.len()).map(|i| id_of(&conn, &format!("m{i}@test.org"))).collect::<Vec<_>>();
    (dir, conn, ids)
}

#[test]
fn completed_mailboxes_select_only_their_own_mail() {
    let (_dir, mut conn, ids) = mailbox_fixture();
    let fi = FastIndex::load(&conn).unwrap();
    let count = |q: &str| execute_count(&conn, &fi, q, NOW).unwrap();
    let query = "from:alice@example.org";
    assert_eq!(count(query), 1);
    assert_eq!(count("from:\"ALICE@EXAMPLE.ORG\""), 1);
    assert_eq!(count("from:alice@examp"), 6);
    let prefix = "from:alice@example.org*";
    let quoted = r#"from:("alice@example.org"*)"#;
    assert_eq!(count(prefix), 6);
    assert_eq!(count(quoted), 6);
    assert_eq!(count(r#"-from:"alice@example.org"*"#), count("-from:alice@example.org*"));
    let matches = |q| thread_matches(&fi, &conn, &parse_query(q).unwrap(), NOW, &ids).unwrap();
    assert_eq!(matches(quoted), matches(prefix));
    assert_eq!(count("from:al+ice@example.org"), 1);
    assert_eq!(count("from:sales*vip@example.org"), 1);
    assert_eq!(count(r#"from:"<a b@evil.example>""#), 0);
    assert_eq!(count(r#"from:"<\"a b\"@evil.example>""#), 1);
    assert_eq!(count(r#"from:"\"a b\"@evil.example""#), 1);
    assert_eq!(count(r#"from:"\"a@b\"@evil.example""#), 1);
    assert_eq!(count(r#"from:"<\"a<\"@example.org>""#), 1);
    let named = r#"from:"Alice Example Org <john@unrelated.test>""#;
    assert_eq!(count(named), 2);
    assert_eq!(thread_matches(&fi, &conn, &parse_query(named).unwrap(), NOW, &ids).unwrap(), [ids[1], ids[12]]);
    assert_eq!(count(r#"from:"Alice Example Org""#), 6);
    assert_eq!(count("to:alice@example.org"), 2);
    assert_eq!(count("from:<alice@host>"), 1);
    assert_eq!(count("to:<alice@host>"), 0);
    assert_eq!(count("(from:alice@example.org or to:alice@example.org) hello -from:alice@example.org.uk"), 2);

    let scoped = parse_query("from:alice@example.org or to:alice@example.org").unwrap();
    assert_eq!(thread_matches(&fi, &conn, &scoped, NOW, &ids).unwrap(), [ids[0], ids[2], ids[3]]);
    let tagged = apply_tags(&mut conn, query, &["work".into()], &[], NOW.now, 0, true).unwrap();
    assert_eq!(tagged.messages_changed, 1);
    assert_eq!(tagged.changed_threads, [thread_of(&conn, "m0@test.org")]);
    let tagged = apply_tags(&mut conn, quoted, &["prefix".into()], &[], NOW.now, 0, true).unwrap();
    assert_eq!(tagged.messages_changed, 6);
}

#[test]
fn completed_mailboxes_cannot_rule_out_an_unreadable_sender() {
    let (_dir, conn) = fixture();
    let fi = FastIndex::load(&conn).unwrap();
    let ann = id_of(&conn, "q1@example.org");
    let bob = id_of(&conn, "a1@example.org");
    conn.execute("DELETE FROM mailboxes WHERE message_id = ?1", [ann]).unwrap();
    conn.execute("INSERT INTO mailbox_pending(message_id) VALUES (?1)", [ann]).unwrap();

    let kept = |query: &str| {
        let expr = parse_query(query).unwrap();
        thread_matches(&fi, &conn, &expr, NOW, &[ann, bob]).unwrap()
    };
    for query in ["not (tag:work and from:bob@example.org)", "not tag:work or not from:bob@example.org"] {
        assert_eq!(kept(query), [ann, bob]);
        assert_eq!(execute_count(&conn, &fi, &format!("id:q1@example.org ({query})"), NOW).unwrap(), 1);
    }
    assert!(kept("not from:bob@example.org").is_empty());
    assert_eq!(kept("id:q1@example.org or not from:bob@example.org"), [ann]);
    assert_eq!(execute_count(&conn, &fi, "dash -from:bob@example.org", NOW).unwrap(), 0);
}

#[test]
fn tags_seen_after_a_refresh() {
    let (_dir, mut conn) = fixture();
    let mut fi = FastIndex::load(&conn).unwrap();
    let res = apply_tags(&mut conn, "from:ann", &["work".into()], &[], NOW.now, 0, true).unwrap();
    fi.take_in(&ThreadFacts::read(&conn, &res.changed_threads).unwrap());
    assert_eq!(execute_count(&conn, &fi, "tag:work and dash", NOW).unwrap(), 1);
    let res = apply_tags(&mut conn, "from:ann", &["spam".into()], &[], NOW.now, 0, true).unwrap();
    fi.take_in(&ThreadFacts::read(&conn, &res.changed_threads).unwrap());
    assert_eq!(execute_count(&conn, &fi, "from:ann and dash", NOW).unwrap(), 0, "spam is excluded");
}

#[test]
fn why_a_thread_matched() {
    let (_dir, conn) = fixture();
    let fi = RwLock::new(FastIndex::load(&conn).unwrap());
    let thread = thread_of(&conn, "q1@example.org");
    let (q1, a1) = (id_of(&conn, "q1@example.org"), id_of(&conn, "a1@example.org"));

    let hits = thread_hits(&fi, &conn, &parse_query("seq").unwrap(), NOW, &[thread]).unwrap();
    assert_eq!(hits.len(), 1);
    assert_eq!((hits[0].message, hits[0].hit.snippet.as_str()), (a1, "Seq is in core, no dash needed... seq-filter does it."));
    assert_eq!(message_id(&hits[0].mail), Some("a1@example.org"));
    assert_eq!(hits[0].author, "Bob Example <bob@example.org>", "the line's own author");
    assert_eq!(hits[0].hit.spans, [(0, 3), (34, 37)]);
    assert!(thread_hits(&fi, &conn, &parse_query("from:ann").unwrap(), NOW, &[thread]).unwrap().is_empty(), "no text terms, no line");

    let fi = fi.read().unwrap();
    assert_eq!(thread_matches(&fi, &conn, &parse_query("threading").unwrap(), NOW, &[q1, a1]).unwrap(), [q1, a1]);
    assert_eq!(thread_matches(&fi, &conn, &parse_query("from:bob and seq").unwrap(), NOW, &[q1, a1]).unwrap(), [a1]);
}

#[test]
fn a_hit_is_in_the_newest_mail_that_matches() {
    // All have the word, so only the sender tells them apart.
    let mail = |from: &str, id: &str, reply_to, hour: u32| {
        message(from, "devel@example.org", id, reply_to, &format!("Mon, 01 Dec 2025 {hour}:00:00 +0000"), "Lists", "More macros here.\n")
    };
    let (_dir, conn) = indexed([
        mail("Ann Example <ann@example.org>", "q1@example.org", None, 10),
        mail("Bob Example <bob@example.org>", "a1@example.org", Some("q1@example.org"), 11),
        mail("Carl Kamensky <carl@example.org>", "l1@example.org", None, 12),
    ]);
    let fi = RwLock::new(FastIndex::load(&conn).unwrap());
    let threads = ["q1@example.org", "l1@example.org"].map(|id| thread_of(&conn, id));
    let all = thread_hits(&fi, &conn, &parse_query("macros").unwrap(), NOW, &threads).unwrap();
    assert_eq!(all.iter().map(|hit| hit.message).collect::<Vec<_>>(), ["a1@example.org", "l1@example.org"].map(|id| id_of(&conn, id)));
    let hits = thread_hits(&fi, &conn, &parse_query("from:ann macros").unwrap(), NOW, &threads).unwrap();
    assert_eq!(hits.iter().map(|hit| (hit.thread, hit.message)).collect::<Vec<_>>(), [(threads[0], id_of(&conn, "q1@example.org"))]);
    assert_eq!(hits[0].author, "Ann Example <ann@example.org>");
}

/// The newest mail matches, so how many came before it costs nothing.
#[test]
fn a_hit_in_the_newest_mail_reads_no_other() {
    let steps = |replies: usize| {
        let mail = |n: usize| {
            let parent = (n > 0).then_some("m0@example.org");
            message("Ann <ann@example.org>", "devel@example.org", &format!("m{n}@example.org"), parent, "Mon, 01 Dec 2025 10:00:00 +0000", "Long", "pizza\n")
        };
        let (_dir, conn) = indexed((0..=replies).map(mail));
        let fi = RwLock::new(FastIndex::load(&conn).unwrap());
        let thread = thread_of(&conn, "m0@example.org");
        let newest: i64 = conn.query_row("SELECT MAX(id) FROM messages WHERE thread_id = ?1", [thread], |r| r.get(0)).unwrap();
        sqlite_steps(&conn, || {
            let hits = thread_hits(&fi, &conn, &parse_query("pizza").unwrap(), NOW, &[thread]).unwrap();
            assert_eq!(hits.iter().map(|hit| hit.message).collect::<Vec<_>>(), [newest]);
        })
    };
    let (short, long) = (steps(50), steps(400));
    println!("SQLite steps: {short} in a thread of 51 mails, {long} in one of 401");
    assert!(long < short + 100, "{short} steps in a thread of 51 mails, {long} in one of 401");
}

#[test]
fn an_or_inside_an_and_stays_one_term() {
    let (_dir, mut conn) = fixture();
    let fi = FastIndex::load(&conn).unwrap();
    let (q1, a1) = (id_of(&conn, "q1@example.org"), id_of(&conn, "a1@example.org"));
    // FTS5 reads `a AND b OR c` as `(a AND b) OR c`: Ann's question has
    // "threading" but is not from Carl.
    let query = "from:carl (pizza or threading)";
    assert_eq!(execute_count(&conn, &fi, query, NOW).unwrap(), 1);
    let full = execute_search(&mut conn, &fi, query, NOW, 9, None).unwrap();
    assert_eq!(full.total, Some(1));
    let rows: i64 = conn.query_row("SELECT COUNT(*) FROM search_results WHERE search_id = 9", [], |r| r.get(0)).unwrap();
    assert_eq!(rows, 1, "only Carl's lunch thread");
    let bob = parse_query("from:bob (pizza or threading)").unwrap();
    assert_eq!(thread_matches(&fi, &conn, &bob, NOW, &[q1, a1]).unwrap(), [a1], "the tree marks Bob's only");
    let thread = thread_of(&conn, "q1@example.org");
    let lock = RwLock::new(fi);
    let hits = thread_hits(&lock, &conn, &bob, NOW, &[thread]).unwrap();
    assert_eq!(hits.iter().map(|h| h.message).collect::<Vec<_>>(), [a1], "the hit line is Bob's");
}

#[test]
fn hit_lines_read_files_without_holding_the_index() {
    let (dir, conn) = fixture();
    let a1 = id_of(&conn, "a1@example.org");
    let thread = thread_of(&conn, "q1@example.org");
    let path: String = conn.query_row("SELECT path FROM files WHERE message_id = ?1", [a1], |r| r.get(0)).unwrap();
    let body = std::fs::read(&path).unwrap();
    // A file that cannot be read until written to: a disk that is slow.
    std::fs::remove_file(&path).unwrap();
    assert!(std::process::Command::new("mkfifo").arg(&path).status().unwrap().success());
    let fi = Arc::new(RwLock::new(FastIndex::load(&conn).unwrap()));
    let reader = {
        let fi = Arc::clone(&fi);
        let index = dir.path().join("index.sqlite");
        std::thread::spawn(move || {
            let conn = open_reader(&index).unwrap();
            thread_hits(&fi, &conn, &parse_query("seq").unwrap(), NOW, &[thread]).unwrap()
        })
    };
    // Once the reader waits on the file, a writer still gets the index.
    std::thread::sleep(Duration::from_millis(300));
    let wrote = !reader.is_finished() && fi.try_write().is_ok();
    std::fs::OpenOptions::new().write(true).open(&path).unwrap().write_all(&body).unwrap();
    let hits = reader.join().unwrap();
    assert!(wrote, "a writer waited for a file read");
    assert_eq!(hits.len(), 1);
}

#[test]
fn filtering_a_thread_by_typed_words() {
    let (_dir, conn) = fixture();
    let thread = thread_of(&conn, "q1@example.org");
    let (q1, a1) = (id_of(&conn, "q1@example.org"), id_of(&conn, "a1@example.org"));
    let text = thread_text::load(&conn, thread).unwrap();
    let ids = |words: &[&str]| -> Vec<i64> {
        let mut ids: Vec<i64> = thread_text::filter(&text, &words.iter().map(|w| (*w).to_owned()).collect::<Vec<_>>()).iter().map(|m| m.id).collect();
        ids.sort_unstable();
        ids
    };
    assert_eq!(ids(&["macro"]), [q1], "a quote is not who said it");
    let mut both = [q1, a1];
    both.sort_unstable();
    assert_eq!(ids(&["das"]), both, "typed so far, anywhere in a word");
    assert_eq!(ids(&["bob", "core"]), [a1], "author and body together");
    let m = thread_text::filter(&text, &["seq-f".to_owned()]);
    assert_eq!(m[0].hit.as_ref().unwrap().snippet, "Seq is in core, no dash needed... seq-filter does it.");
}

#[test]
fn people_by_name_or_address() {
    let (_dir, conn) = fixture();
    let book = Book::load(&conn).unwrap();
    let found = book.lookup("kamen", 10);
    assert_eq!((found[0].name.as_str(), found[0].address.as_str()), ("Carl Kamensky", "carl@example.org"));
    assert_eq!(book.lookup("example.org", 2).len(), 2);
}
