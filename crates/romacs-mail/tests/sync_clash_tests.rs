//! Folder passes over files that are in each other's way: what the server is
//! asked to change, what the files are named, and what is remembered.

use romacs_mail::db::index::index_maildir;
use romacs_mail::db::schema::{open_reader, open_writer};
use romacs_mail::model::{MailConfig, MailError};
use romacs_mail::net::{ImapClient, SyncMode};
use romacs_mail::sync::SyncHost;
use romacs_mail::sync::flags::Flags;
use romacs_mail::sync::folder::{FolderError, FolderJob, Run, sync_folder};
use romacs_mail::sync::store::{CommitOutcome, SyncCommit, apply_commit, load_folder};
use rusqlite::Connection;
use std::collections::BTreeMap;
use std::fmt::Write as _;
use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::sync::Mutex;
use std::time::Duration;
use tempfile::TempDir;

struct Writer(Mutex<Connection>);

impl SyncHost for Writer {
    fn commit(&self, mut commit: SyncCommit) -> Result<CommitOutcome, MailError> {
        apply_commit(&mut self.0.lock().expect("writer"), &MailConfig::default(), &mut commit)
    }
    fn arrived(&self, _: &str, _: &str, _: usize, _: &[i64]) {}
    fn status_changed(&self) {}
}

/// A mail root with an index, and a server that has `INBOX`: the mail and the
/// flags of each UID.  It gives no mail named `refused` or `absent`.
struct World {
    dir: TempDir,
    writer: Writer,
    mode: SyncMode,
    server: BTreeMap<u32, (&'static str, &'static str)>,
}

/// Answer one connection until it ends.  Returns the commands that would
/// change something or read a mail.
fn serve(stream: UnixStream, mails: &BTreeMap<u32, (&str, &str)>) -> Vec<String> {
    let mut out = stream.try_clone().expect("clone");
    out.write_all(b"* OK Ready\r\n").expect("greet");
    let mut asked = Vec::new();
    for line in BufReader::new(stream).lines() {
        let line = line.expect("line");
        let (tag, command) = line.split_once(' ').expect("tag");
        let mut reply = String::new();
        if command.starts_with("SELECT") || command.starts_with("EXAMINE") {
            reply = format!("* {} EXISTS\r\n* OK [UIDVALIDITY 7] ok\r\n", mails.len());
        } else if command.starts_with("UID FETCH") && !command.contains("BODY.PEEK[]") {
            for (n, (uid, (id, flags))) in mails.iter().enumerate() {
                let flags = Flags::from_letters(flags).imap_names().join(" ");
                let head = if command.contains("MESSAGE-ID") {
                    let head = format!("Message-ID: <{id}@example.org>\r\n\r\n");
                    format!(" BODY[HEADER.FIELDS (MESSAGE-ID)] {{{}}}\r\n{head}", head.len())
                } else {
                    String::new()
                };
                write!(reply, "* {} FETCH (UID {uid} FLAGS ({flags}){head})\r\n", n + 1).expect("reply");
            }
        } else if command.contains("BODY.PEEK[]") {
            let uid = command.split(' ').nth(2).and_then(|uid| uid.parse().ok()).expect("uid");
            asked.push(command.to_owned());
            let id = mails[&uid].0;
            if id == "refused" {
                out.write_all(format!("{tag} NO cannot open it\r\n").as_bytes()).expect("refuse");
                continue;
            }
            if id != "absent" {
                let text = format!("Message-ID: <{id}@example.org>\r\n\r\nbody\r\n");
                reply = format!("* 1 FETCH (UID {uid} BODY[] {{{}}}\r\n{text})\r\n", text.len());
            }
        } else if command != "LOGOUT" && !command.starts_with("UID SEARCH") {
            asked.push(command.to_owned());
        }
        out.write_all(format!("{reply}{tag} OK done\r\n").as_bytes()).expect("reply");
    }
    asked
}

impl World {
    /// `files` are paths below the root and the mail each has.
    fn new(mode: SyncMode, files: &[(&str, &str)], server: &[(u32, &'static str, &'static str)]) -> Self {
        let dir = tempfile::tempdir().expect("tempdir");
        for (path, id) in files {
            let path = dir.path().join("Mail").join(path);
            for sub in ["cur", "new"] {
                std::fs::create_dir_all(path.parent().expect("sub").with_file_name(sub)).expect("mkdir");
            }
            std::fs::write(path, format!("Message-ID: <{id}@example.org>\nFrom: {id}@example.org\nSubject: {id}\n\nbody\n")).expect("write");
        }
        let conn = open_writer(&dir.path().join("i.sqlite")).expect("open");
        let server = server.iter().map(|&(uid, id, flags)| (uid, (id, flags))).collect();
        let world = Self { dir, writer: Writer(Mutex::new(conn)), mode, server };
        world.rescan();
        world
    }

    /// As the daemon does when files change.
    fn rescan(&self) {
        let config = MailConfig { root: self.path("").to_string_lossy().into_owned(), ..MailConfig::default() };
        index_maildir(&mut self.writer.0.lock().expect("writer"), &config, |_, _| {}).expect("index");
    }

    fn copy(&self, from: &str, to: &str) {
        std::fs::copy(self.path(from), self.path(to)).expect("copy");
        self.rescan();
    }

    fn path(&self, file: &str) -> PathBuf {
        self.dir.path().join("Mail").join(file)
    }

    fn remove(&self, file: &str) {
        std::fs::remove_file(self.path(file)).expect("remove");
        self.rescan();
    }

    /// One pass over the inbox: what the server was asked.
    fn pass(&self) -> Vec<String> {
        let (done, asked) = self.try_pass();
        done.expect("pass");
        asked
    }

    fn try_pass(&self) -> (Result<(), FolderError>, Vec<String>) {
        let job = FolderJob {
            account: "A".into(),
            server: "INBOX".into(),
            local_rel: "Inbox".into(),
            dir: self.path("Inbox"),
            mode: self.mode,
            announce: false,
        };
        let reader = open_reader(&self.dir.path().join("i.sqlite")).expect("reader");
        let (ours, theirs) = UnixStream::pair().expect("pair");
        std::thread::scope(|scope| {
            let asked = scope.spawn(|| serve(theirs, &self.server));
            let (mut client, _) = ImapClient::from_connected_stream(ours, Duration::from_secs(5)).expect("client");
            let done = sync_folder(&mut client, &reader, &job, &Run::Real(&self.writer)).map(|_| ());
            drop(client);
            (done, asked.join().expect("server"))
        })
    }

    /// The files' names below the root and the mail in each.
    fn files(&self) -> Vec<(String, String)> {
        let mut found = Vec::new();
        for folder in ["All", "Inbox"] {
            for path in romacs_mail::maildir::list_message_files(&self.path(folder)).expect("list").0 {
                let text = std::fs::read_to_string(&path).expect("read");
                let id = text.split_once('<').and_then(|(_, rest)| rest.split_once('@')).expect("id").0.to_owned();
                found.push((format!("{folder}/{}", path.file_name().expect("name").to_string_lossy()), id));
            }
        }
        found.sort();
        found
    }

    /// UID, file and agreed flags of each row, and the mark.
    fn rows(&self) -> (Vec<(u32, String, String)>, u32) {
        let state = load_folder(&self.writer.0.lock().expect("writer"), "A", "INBOX").expect("load").expect("state");
        let mut rows: Vec<_> = state.pairs.into_iter().map(|p| (p.uid, p.base, p.flags.letters())).collect();
        rows.sort();
        (rows, state.highest)
    }
}

fn row(uid: u32, base: &str, flags: &str) -> (u32, String, String) {
    (uid, base.into(), flags.into())
}

const NOTHING: [&str; 0] = [];

/// The mail has a copy in another folder, whose new name is another mail's.
/// Also when the pass that adopts the mail meets it, the next ones try again.
#[test]
fn flags_from_the_server_replace_no_other_mail_and_hold_up_no_sync() {
    let world = World::new(
        SyncMode::TwoWay,
        &[("Inbox/cur/one:2,", "one"), ("All/cur/copy:2,", "one"), ("All/cur/copy:2,S", "two"), ("Inbox/cur/three:2,", "three")],
        &[(1, "one", "S"), (2, "three", "S")],
    );
    for _ in 0..2 {
        assert_eq!(world.pass(), NOTHING);
        let files = [("All/copy:2,", "one"), ("All/copy:2,S", "two"), ("Inbox/one:2,", "one"), ("Inbox/three:2,S", "three")];
        assert_eq!(world.files(), files.map(|(name, id)| (name.to_owned(), id.to_owned())));
        assert_eq!(world.rows(), (vec![row(1, "one", ""), row(2, "three", "S")], 2));
    }
    world.remove("All/cur/copy:2,S");
    for _ in 0..2 {
        assert_eq!(world.pass(), NOTHING);
        assert!(world.path("Inbox/cur/one:2,S").is_file() && world.path("All/cur/copy:2,S").is_file());
        assert_eq!(world.rows(), (vec![row(1, "one", "S"), row(2, "three", "S")], 2));
    }
}

/// Two files with one base: which of them the row is of cannot be told, so
/// neither they nor the server's mail change until one is left.
#[test]
fn files_with_one_base_change_nothing_until_one_is_left() {
    for (agreed, other, server) in [("", "S", ""), ("S", "", "S"), ("", "S", "S"), ("FS", "S", "F")] {
        let (one, two) = (format!("Inbox/cur/one:2,{agreed}"), format!("Inbox/cur/one:2,{other}"));
        let mut world = World::new(SyncMode::TwoWay, &[(&one, "one")], &[(1, "one", agreed)]);
        assert_eq!(world.pass(), NOTHING);
        world.copy(&one, &two);
        let files = world.files();
        world.server.insert(1, ("one", server));
        for _ in 0..2 {
            assert_eq!(world.pass(), NOTHING, "{agreed} {other} {server}");
            assert_eq!(world.files(), files, "{agreed} {other} {server}");
            assert_eq!(world.rows(), (vec![row(1, "one", agreed)], 1));
        }
        world.remove(&two);
        assert_eq!(world.pass(), NOTHING, "{agreed} {other} {server}");
        assert_eq!(world.rows(), (vec![row(1, "one", server)], 1));
        assert_eq!(world.files(), [(format!("Inbox/one:2,{server}"), "one".to_owned())]);
    }
}

/// The mail goes from the server, or its files go, while there are two.
#[test]
fn a_row_of_files_with_one_base_goes_only_with_the_last() {
    let mut world = World::new(SyncMode::TwoWay, &[("Inbox/cur/one:2,", "one")], &[(1, "one", ""), (2, "two", "")]);
    world.server.remove(&2);
    world.pass();
    world.copy("Inbox/cur/one:2,", "Inbox/cur/one:2,S");
    world.server.remove(&1);
    assert_eq!(world.pass(), NOTHING);
    assert_eq!(world.rows().0, [row(1, "one", "")], "expunged");
    world.remove("Inbox/cur/one:2,S");
    assert_eq!(world.pass(), NOTHING);
    assert_eq!(world.rows().0, [row(0, "one", "")]);
    world.copy("Inbox/cur/one:2,", "Inbox/cur/one:2,S");
    world.remove("Inbox/cur/one:2,");
    world.remove("Inbox/cur/one:2,S");
    assert_eq!(world.pass(), NOTHING);
    assert_eq!(world.rows().0, []);
}

/// Nor is one of them uploaded.
#[test]
fn files_with_one_base_are_not_uploaded_until_one_is_left() {
    let world = World::new(SyncMode::PullPush, &[("Inbox/cur/one:2,", "one"), ("Inbox/cur/one:2,S", "two")], &[]);
    assert_eq!(world.pass(), NOTHING);
    assert_eq!(world.rows().0, []);
}

/// A folder adopted with two such files: a row would be of either's mail, so
/// there is none, and what one is does not go to the other's.
#[test]
fn files_with_one_base_are_not_adopted() {
    for left in ["", "S"] {
        let world = World::new(
            SyncMode::TwoWay,
            &[("Inbox/cur/one:2,", "one"), ("Inbox/cur/one:2,S", "two")],
            &[(1, "one", ""), (2, "two", "S")],
        );
        assert_eq!(world.pass(), ["UID FETCH 1 (BODY.PEEK[])", "UID FETCH 2 (BODY.PEEK[])"]);
        assert_eq!(world.pass(), NOTHING);
        world.remove(&format!("Inbox/cur/one:2,{}", if left.is_empty() { "S" } else { "" }));
        for _ in 0..2 {
            assert_eq!(world.pass(), NOTHING);
            assert!(world.path(&format!("Inbox/cur/one:2,{left}")).is_file());
            assert!(world.rows().0.iter().all(|row| row.1 != "one"));
        }
    }
}

/// A folder that cannot be listed is no folder without mail: its pairs stay,
/// and flags go both ways again once it is back.
#[test]
fn a_folder_that_is_gone_or_unreadable_forgets_no_pair() {
    let mut world = World::new(SyncMode::TwoWay, &[("Inbox/cur/one:2,", "one")], &[(1, "one", "")]);
    assert_eq!(world.pass(), NOTHING);
    let known = (vec![row(1, "one", "")], 1);
    let (inbox, away) = (world.path("Inbox"), world.path("away"));
    let stopped = |world: &World, why: &str| {
        let (done, asked) = world.try_pass();
        assert!(matches!(&done, Err(FolderError::Folder(said)) if said.contains(why)), "{done:?}");
        assert_eq!(asked, NOTHING);
        assert_eq!(world.rows(), known);
    };

    std::fs::rename(&inbox, &away).expect("unmount");
    stopped(&world, "mounted");
    // The mount point is left, empty.
    std::fs::create_dir(&inbox).expect("mount point");
    stopped(&world, "mounted");
    // A file is no directory to read, whoever asks.
    std::fs::write(inbox.join("cur"), "").expect("write");
    stopped(&world, "Inbox");
    std::fs::remove_dir_all(&inbox).expect("remove");
    std::fs::rename(&away, &inbox).expect("mount");
    // Half of it is no folder either: Romacs makes both.
    for sub in ["cur", "new"] {
        std::fs::rename(inbox.join(sub), &away).expect("away");
        stopped(&world, "mounted");
        std::fs::rename(&away, inbox.join(sub)).expect("back");
    }

    world.server.insert(1, ("one", "S"));
    assert_eq!(world.pass(), NOTHING);
    assert!(world.path("Inbox/cur/one:2,S").is_file());
    // The last file gone, the folder still there: that is for good.
    world.remove("Inbox/cur/one:2,S");
    assert_eq!(world.pass(), NOTHING);
    assert_eq!(world.rows(), (vec![], 1));
    // Without pairs there is nothing to lose with it.
    std::fs::remove_dir_all(&inbox).expect("remove");
    assert_eq!(world.pass(), NOTHING);
}

/// It is asked for in every pass, the mail after it once, and no flag waits.
#[test]
fn mail_the_server_withholds_holds_up_no_other_and_is_not_given_up() {
    let get = |uid: u32| format!("UID FETCH {uid} (BODY.PEEK[])");
    let withheld = |world: &World| {
        let (done, asked) = world.try_pass();
        assert!(matches!(&done, Err(FolderError::Folder(why)) if why.starts_with("2 new") && why.contains("UID 2")), "{done:?}");
        asked
    };
    let mut world = World::new(SyncMode::TwoWay, &[], &[(1, "one", ""), (2, "refused", ""), (3, "absent", ""), (4, "four", "")]);
    assert_eq!(withheld(&world), [get(1), get(2), get(3), get(4)]);
    let ids = |world: &World| world.files().into_iter().map(|(_, id)| id).collect::<Vec<_>>();
    assert_eq!(ids(&world), ["one", "four"]);
    let (rows, mark) = world.rows();
    assert_eq!((rows.iter().map(|row| row.0).collect::<Vec<_>>(), mark), (vec![1, 4], 1));

    let four = format!("Inbox/new/{}:2,", rows[1].1);
    let read = four.replace("/new/", "/cur/") + "S";
    std::fs::rename(world.path(&four), world.path(&read)).expect("read it");
    world.rescan();
    assert_eq!(withheld(&world), [get(2), get(3), "UID STORE 4 +FLAGS.SILENT (\\Seen)".to_owned()]);
    world.server.insert(4, ("four", "S"));
    world.remove(&read);
    for _ in 0..2 {
        assert_eq!(withheld(&world), [get(2), get(3)], "deleted here, so not fetched again");
    }

    world.server.insert(2, ("two", ""));
    world.server.insert(3, ("three", ""));
    assert_eq!(world.pass(), [get(2), get(3)]);
    assert_eq!(world.pass(), NOTHING);
    world.server.insert(5, ("five", ""));
    assert_eq!(world.pass(), [get(5)]);
    assert_eq!(world.pass(), NOTHING);
    assert_eq!(ids(&world), ["one", "two", "three", "five"]);
    let (rows, mark) = world.rows();
    assert_eq!((rows.iter().map(|row| row.0).collect::<Vec<_>>(), mark), (vec![1, 2, 3, 5], 5));
}

#[test]
fn a_folder_that_gives_no_mail_is_not_asked_for_all_of_it() {
    let server: Vec<_> = (1..=50).map(|uid| (uid, "refused", "")).collect();
    let (done, asked) = World::new(SyncMode::Pull, &[], &server).try_pass();
    assert!(matches!(done, Err(FolderError::Folder(_))), "{done:?}");
    assert_eq!(asked.len(), 10);
}
