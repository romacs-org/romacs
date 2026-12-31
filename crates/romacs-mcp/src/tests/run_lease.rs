//! An attachment is to one run: the acknowledgement names it, and a request
//! for another is refused before it takes or ends anything.

use super::*;

/// A session's host as `run` makes it, short of its harness and socket.
struct Session {
    dir: PathBuf,
    host: Host,
}

impl Session {
    /// One launched with FLAGS and the run note NOTE.
    fn launched(name: &str, note: &str, flags: &[&str]) -> Self {
        let dir = test_session(name);
        let args = ["--dir", dir.to_str().unwrap(), "--socket", "/k", "--note", note];
        let config = parse(args.iter().chain(flags).map(|&arg| arg.to_owned()).collect()).unwrap();
        let (mut store, host_run) = open_store(&config).unwrap();
        if !config.notes_only {
            let tip = store.tip(0).unwrap();
            write_host_meta(&config, 0, tip, &host_run, &mut store).unwrap();
        }
        Self { dir, host: Host::new(test_shared(store)) }
    }

    /// One whose run its editor named `run-a`.
    fn named(name: &str, flags: &[&str]) -> Self {
        Self::launched(name, r#"{"type":"run","hostRun":"run-a"}"#, flags)
    }

    fn published(&self, file: &str) -> Json {
        serde_json::from_str(&std::fs::read_to_string(self.dir.join(file)).unwrap()).unwrap()
    }

    fn attached(&self) -> Option<u64> {
        self.host.lock().attached.as_ref().map(|(id, _)| *id)
    }
}

impl Drop for Session {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

/// An editor that asked HOST to attach, and the id it got.
struct Editor {
    id: Option<u64>,
    stream: BufReader<UnixStream>,
}

impl Editor {
    fn ask(host: &Host, request: &Json, harness: bool) -> Self {
        let (server, client) = UnixStream::pair().unwrap();
        // A line missing fails the test, never hangs it.
        client.set_read_timeout(Some(std::time::Duration::from_secs(5))).unwrap();
        let id = attach(host, server, &json!({"attach": request}), harness);
        Self { id, stream: BufReader::new(client) }
    }

    /// The next line, or none once the host let this editor go.
    fn line(&mut self) -> Option<String> {
        let mut line = String::new();
        let read = self.stream.read_line(&mut line).unwrap();
        (read > 0).then(|| line.trim_end().to_owned())
    }

    /// The host's own next word, past the records it replays.
    fn told(&mut self) -> Option<Json> {
        loop {
            let said: Json = serde_json::from_str(&self.line()?).unwrap();
            if said.get("t").is_none() { return Some(said); }
        }
    }
}

const HARNESS: &[&str] = &["--", "cat"];

#[test]
fn a_ring_s_acknowledgement_names_the_run_its_note_named() {
    let session = Session::named("run-ring", &["--ring", "--", "cat"]);
    let ack = Editor::ask(&session.host, &json!({"from": 0, "run": "run-a"}), true).told().unwrap();
    assert_eq!((&ack["ring"], &ack["hostRun"]), (&json!(true), &json!("run-a")));
    assert_eq!(session.published("host.json")["hostRun"], "run-a");
    assert_eq!(session.published("status.json")["hostRun"], "run-a");
}

#[test]
fn a_warm_journal_s_acknowledgement_names_its_run_alone() {
    let session = Session::named("run-warm", HARNESS);
    session.host.lock().output(&["{}".to_owned()]);
    let mut editor = Editor::ask(&session.host, &json!({"from": 1, "run": "run-a"}), true);
    assert_eq!(editor.told(), Some(json!({"attached": 1, "hostRun": "run-a"})));
}

#[test]
fn a_cold_summary_names_its_run() {
    let session = Session::named("run-cold", HARNESS);
    let ack = Editor::ask(&session.host, &json!({"from": 0, "run": "run-a"}), true).told().unwrap();
    assert_eq!((&ack["coldSummary"], &ack["hostRun"]), (&json!(true), &json!("run-a")));
    assert_eq!(session.published("host.json")["hostRun"], "run-a");
}

#[test]
fn a_journal_with_no_known_run_refuses_none_and_names_none() {
    let dir = test_session("run-bare");
    let host = Host::new(test_shared(Store::open(&dir).unwrap()));
    let mut editor = Editor::ask(&host, &json!({"from": 1, "run": "run-b"}), true);
    assert_eq!(editor.line().as_deref(), Some(r#"{"attached":1}"#));
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn a_notes_only_host_takes_notes_whatever_run_is_asked_for() {
    let session = Session::named("run-notes", &["--notes-only"]);
    let mut editor = Editor::ask(&session.host, &json!({"from": 1, "run": "run-b"}), false);
    assert_eq!(editor.told(), Some(json!({"attached": 1, "notesOnly": true})));
}

#[test]
fn a_notes_only_ring_never_speaks_for_a_run() {
    let session = Session::named("run-notes-ring", &["--notes-only", "--ring"]);
    let mut editor = Editor::ask(&session.host, &json!({"from": 1, "run": "run-b"}), false);
    let ack = editor.told().unwrap();
    assert_eq!((&ack["attached"], &ack["notesOnly"], ack.get("hostRun")), (&json!(1), &json!(true), None));
}

#[test]
fn an_editor_that_names_no_run_attaches_as_before() {
    let session = Session::named("run-unasked", HARNESS);
    let first = Editor::ask(&session.host, &json!({"from": 1}), true);
    let mut second = Editor::ask(&session.host, &json!({"from": 1}), true);
    assert_eq!((first.id, second.id), (Some(1), None));
    assert_eq!(second.told().unwrap()["refused"], "attached");
    assert_eq!(Editor::ask(&session.host, &json!({"from": 1, "steal": true}), true).id, Some(2));
}

#[test]
fn a_host_launched_without_a_run_id_makes_its_own() {
    let session = Session::launched("run-own", r#"{"type":"run"}"#, HARNESS);
    let ack = Editor::ask(&session.host, &json!({"from": 0}), true).told().unwrap();
    let run = ack["hostRun"].as_str().unwrap();
    assert!(run.starts_with(&format!("{}-", std::process::id())), "{run}");
    assert_eq!(session.published("host.json")["hostRun"], run);
}

#[test]
fn a_steal_meant_for_another_run_leaves_the_attachment() {
    let session = Session::named("run-steal", HARNESS);
    let mut first = Editor::ask(&session.host, &json!({"from": 1, "run": "run-a"}), true);
    assert_eq!(first.told().unwrap()["attached"], 1);
    let mut thief = Editor::ask(&session.host, &json!({"from": 1, "steal": true, "run": "run-b"}), true);
    assert_eq!((thief.id, thief.told()), (None, Some(json!({"refused": "run", "hostRun": "run-a"}))));
    assert_eq!(thief.line(), None);
    // Attached still, and served.
    assert_eq!(session.attached(), Some(1));
    assert!(session.host.lock().note(1, &json!({"type": "plan"})));
    let record: Json = serde_json::from_str(&first.line().unwrap()).unwrap();
    assert_eq!(record["note"]["type"], "plan");
    // One for this run takes it.
    assert_eq!(Editor::ask(&session.host, &json!({"from": 1, "steal": true, "run": "run-a"}), true).id, Some(2));
}

#[test]
fn an_ended_run_still_refuses_an_editor_after_another() {
    let session = Session::named("run-ended-other", HARNESS);
    session.host.lock().exit(0);
    let mut editor = Editor::ask(&session.host, &json!({"from": 1, "run": "run-b"}), true);
    assert_eq!((editor.id, editor.told()), (None, Some(json!({"refused": "run", "hostRun": "run-a"}))));
}

#[test]
fn an_ended_run_lets_its_own_editor_go_without_a_word() {
    let session = Session::named("run-ended-own", HARNESS);
    session.host.lock().exit(0);
    let mut editor = Editor::ask(&session.host, &json!({"from": 1, "run": "run-a"}), true);
    assert_eq!((editor.id, editor.line()), (None, None));
}
