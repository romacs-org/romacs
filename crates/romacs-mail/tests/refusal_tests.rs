//! What a server refuses, told from a connection that broke: the first stops
//! one folder, the second the account's pass.

use romacs_mail::maildir::deliver;
use romacs_mail::model::MailError;
use romacs_mail::net::{ErrorKind, FlagOp, ImapClient, NetError, SyncMode};
use romacs_mail::sync::SyncHost;
use romacs_mail::sync::folder::{FolderError, FolderJob, Run, sync_folder};
use romacs_mail::sync::store::{CommitOutcome, SYNC_SCHEMA, SyncCommit, load_folder};
use rusqlite::Connection;
use std::io::Write;
use std::net::Shutdown;
use std::os::unix::net::UnixStream;
use std::sync::Mutex;
use std::time::Duration;

/// A client whose server, the second value, says REPLIES whatever it is
/// asked, and then no more.
fn scripted(replies: &str) -> (ImapClient<UnixStream>, UnixStream) {
    let (stream, mut server) = UnixStream::pair().expect("pair");
    server.write_all(b"* OK Ready\r\n").expect("greeting");
    server.write_all(replies.as_bytes()).expect("replies");
    server.shutdown(Shutdown::Write).expect("end");
    let (client, _) = ImapClient::from_connected_stream(stream, Duration::from_secs(5)).expect("client");
    (client, server)
}

/// The UIDs of each commit.
#[derive(Default)]
struct Commits(Mutex<Vec<Vec<u32>>>);

impl SyncHost for Commits {
    fn commit(&self, commit: SyncCommit) -> Result<CommitOutcome, MailError> {
        self.0.lock().expect("commits").push(commit.rows.iter().map(|p| p.uid).collect());
        Ok(CommitOutcome::default())
    }
    fn arrived(&self, _: &str, _: &str, _: usize, _: &[i64]) {}
    fn status_changed(&self) {}
}

#[test]
fn a_refused_command_is_told_from_a_broken_reply() {
    type Command = fn(&mut ImapClient<UnixStream>) -> Result<(), NetError>;
    let commands: [(&str, Command); 4] = [
        ("SELECT", |c| c.select("A").map(drop)),
        ("FETCH", |c| c.uid_fetch_body(1).map(drop)),
        ("STORE", |c| c.uid_store_flags("1", FlagOp::Add, &["\\Seen"])),
        // Refused before the message was asked for.
        ("APPEND", |c| c.append("A", &[], None, b"x").map(drop)),
    ];
    let replies = [
        ("A0001 NO read-only\r\n", ErrorKind::ImapRefused),
        ("A0001 BAD what\r\n", ErrorKind::ImapRefused),
        // Neither refuses the command, whatever its tag.
        ("A0001 BYE leaving\r\n", ErrorKind::Imap),
        ("A0001 PREAUTH hello\r\n", ErrorKind::Imap),
        ("* 1 FETCH (UID\r\n", ErrorKind::Imap),
        ("", ErrorKind::Network),
    ];
    for (name, command) in commands {
        for (reply, kind) in replies {
            let (mut client, _server) = scripted(reply);
            assert_eq!(command(&mut client).expect_err(name).kind, kind, "{name}: {reply:?}");
        }
    }
    let (mut client, _server) = scripted("+ go on\r\nA0001 NO full\r\n");
    let error = client.append("A", &[], None, b"x").expect_err("full");
    assert_eq!(error.kind, ErrorKind::ImapRefused, "refused with the message");
    let (mut client, _server) = scripted("A0001 OK done\r\n");
    let error = client.append("A", &[], None, b"x").expect_err("no message sent yet");
    assert_eq!(error.kind, ErrorKind::Imap, "done before the message was asked for");
}

fn folders(root: &std::path::Path) -> (FolderJob, FolderJob) {
    let job = |name: &str| FolderJob {
        account: "A".into(),
        server: name.into(),
        local_rel: name.into(),
        dir: root.join(name),
        mode: SyncMode::TwoWay,
        announce: false,
    };
    (job("Shared"), job("Inbox"))
}

#[test]
fn nil_is_a_keyword_only_in_a_flags_list() {
    let (mut client, _server) = scripted(
        "* 1 FETCH (UID 10 FLAGS (\\Seen NIL))\r\nA0001 OK flags\r\n\
         * 1 FETCH (UID 10 FLAGS NIL)\r\nA0002 OK flags\r\n",
    );
    let rows = client.uid_fetch_flags("10").expect("NIL keyword");
    assert_eq!(rows[0].flags, ["\\Seen", "NIL"]);
    let missing = client.uid_fetch_flags("10").expect_err("missing list");
    assert_eq!(missing.kind, ErrorKind::ImapRefused);
}

#[test]
fn duplicate_flags_fields_cannot_clear_seen() {
    let (mut client, _server) = scripted(
        "* 1 FETCH (UID 10 FLAGS (\\Seen) FLAGS (()))\r\nA0001 OK flags\r\n",
    );
    let error = client.uid_fetch_flags("10").expect_err("ambiguous FLAGS");
    assert_eq!(error.kind, ErrorKind::ImapRefused);
}

#[test]
fn missing_flags_are_not_empty_in_either_duplicate_order() {
    let (mut client, _server) = scripted(
        "* 1 FETCH (UID 10)\r\n\
         * 2 FETCH (UID 11 FLAGS (\\Seen))\r\n\
         * 1 FETCH (UID 10 FLAGS ())\r\n\
         * 2 FETCH (UID 11)\r\n\
         * 1 FETCH (UID 10 flags (\\Flagged))\r\n\
         A0001 OK flags\r\n\
         * 1 FETCH (UID 10 FLAGS NIL)\r\nA0002 OK flags\r\n\
         * 1 FETCH (UID 10 FLAGS (()))\r\nA0003 OK flags\r\n",
    );
    let rows = client.uid_fetch_flags("10:*").expect("both UIDs have flags");
    let flags: Vec<_> = rows.into_iter().map(|row| (row.uid, row.flags)).collect();
    assert_eq!(
        flags,
        [(11, vec!["\\Seen".to_owned()]), (10, vec![]), (10, vec!["\\Flagged".to_owned()])]
    );
    for malformed in ["FLAGS NIL", "FLAGS (())"] {
        let missing = client.uid_fetch_flags("10").expect_err(malformed);
        assert_eq!(missing.kind, ErrorKind::ImapRefused);
    }
}

#[test]
fn missing_flags_are_not_empty() {
    let tmp = tempfile::tempdir().expect("tmp");
    let db = Connection::open_in_memory().expect("db");
    db.execute_batch(SYNC_SCHEMA).expect("schema");
    db.execute_batch(
        "INSERT INTO sync_folders VALUES ('A', 'Shared', 7, 10);
         INSERT INTO sync_files VALUES ('A', 'Shared', 'old', 10, 'S');",
    )
    .expect("seen pair");
    let (shared, inbox) = folders(tmp.path());
    let seen = deliver(&shared.dir, "old", "S", b"old").expect("seen");
    let state = || load_folder(&db, "A", "Shared").expect("load").expect("stored");
    let before = state();
    let opened = "* 1 EXISTS\r\n* OK [UIDVALIDITY 7] ok\r\n";
    let (mut client, _server) = scripted(&format!(
        "{opened}A0001 OK opened\r\n* 1 FETCH (UID 10)\r\nA0002 OK flags\r\n\
         {opened}A0003 OK opened\r\n* 1 FETCH (UID 4 FLAGS ())\r\nA0004 OK flags\r\n\
         * 1 FETCH (UID 4 BODY[] {{3}}\r\none)\r\nA0005 OK body\r\n"
    ));
    let commits = Commits::default();
    let refused = sync_folder(&mut client, &db, &shared, &Run::Real(&commits));
    assert!(matches!(refused, Err(FolderError::Folder(_))), "{refused:?}");
    assert!(commits.0.lock().expect("commits").is_empty());
    assert_eq!(state(), before);
    assert!(seen.is_file());
    sync_folder(&mut client, &db, &inbox, &Run::Real(&commits)).expect("the next folder");
    assert_eq!(commits.0.lock().expect("commits").last(), Some(&vec![4]));
}

#[test]
fn a_refused_store_stops_its_folder_and_not_the_next() {
    let tmp = tempfile::tempdir().expect("tmp");
    let db = Connection::open_in_memory().expect("db");
    db.execute_batch(SYNC_SCHEMA).expect("schema");
    let (shared, inbox) = folders(tmp.path());
    // Read here since the state was written, so the pass stores \Seen.
    deliver(&shared.dir, "old,U=1", "S", b"old").expect("old");
    std::fs::write(shared.dir.join(".mbsyncstate"), "FarUidValidity 7\nMaxPulledUid 10\n\n10 1 \n").expect("state");
    let opened = "* 1 EXISTS\r\n* OK [UIDVALIDITY 7] ok\r\n";
    let first = format!("{opened}A0001 OK opened\r\n* 1 FETCH (UID 10 FLAGS ())\r\nA0002 OK flags\r\n");

    let commits = Commits::default();
    let (mut client, _server) = scripted(&format!(
        "{first}A0003 NO read-only\r\n{opened}A0004 OK opened\r\n\
         * 1 FETCH (UID 4 FLAGS ())\r\nA0005 OK flags\r\n\
         * 1 FETCH (UID 4 BODY[] {{3}}\r\none)\r\nA0006 OK body\r\n"
    ));
    let refused = sync_folder(&mut client, &db, &shared, &Run::Real(&commits));
    assert!(matches!(&refused, Err(FolderError::Folder(why)) if why.contains("read-only")), "{refused:?}");
    sync_folder(&mut client, &db, &inbox, &Run::Real(&commits)).expect("the next folder");
    assert_eq!(commits.0.lock().expect("commits").last(), Some(&vec![4]));

    // A reply that makes no sense leaves nothing to trust for the next one.
    let (mut client, _server) = scripted(&format!("{first}* 1 FETCH (UID\r\n"));
    let broken = sync_folder(&mut client, &db, &shared, &Run::Real(&Commits::default()));
    assert!(matches!(broken, Err(FolderError::Net(_))), "{broken:?}");
}
