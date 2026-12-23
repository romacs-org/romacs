use super::*;

#[test]
fn an_unterminated_record_survives_the_next_append() {
    let dir = test_session("unterminated");
    let path = dir.join("journal.jsonl");
    std::fs::write(&path, br#"{"seq":5,"in":{"romacsRequest":8}}"#).unwrap();
    let mut store = Store::open(&dir).unwrap();
    assert_eq!(store.tip(0).unwrap(), (5, 8));
    store.keep(&[record(6, "note", "{}")], false).unwrap();
    let lines = attached_lines(test_shared(store), 1, 2);
    assert_eq!(lines[0], r#"{"seq":5,"in":{"romacsRequest":8}}"#);
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn torn_utf8_does_not_hide_later_records_from_replay_or_the_next_host() {
    let dir = test_session("torn");
    let path = dir.join("journal.jsonl");
    let torn = b"{\"seq\":1}\n{\"seq\":2,\"out\":\"\xce";
    std::fs::write(&path, torn).unwrap();
    let mut store = Store::open(&dir).unwrap();
    store
        .keep(&[record(2, "in", r#"{"romacsRequest":9}"#)], false)
        .unwrap();
    assert!(std::fs::read(&path).unwrap().starts_with(torn));
    let store = Store::open(&dir).unwrap();
    assert_eq!(store.tip(0).unwrap(), (2, 9));
    let lines = attached_lines(test_shared(store), 1, 3);
    assert_eq!(lines[1], r#"{"storage":"gap"}"#);
    assert_eq!(serde_json::from_str::<Json>(&lines[2]).unwrap()["seq"], 2);
    std::fs::remove_dir_all(dir).unwrap();
}

fn waiting_editor(socket: &Path) -> BufReader<UnixStream> {
    let mut editor = UnixStream::connect(socket).unwrap();
    editor
        .set_read_timeout(Some(std::time::Duration::from_secs(5)))
        .unwrap();
    writeln!(
        editor,
        "{}",
        json!({"attach":{"storageWarnings":true,"steal":true}})
    )
    .unwrap();
    BufReader::new(editor)
}

fn receive(editor: &mut BufReader<UnixStream>) -> Json {
    let mut line = String::new();
    editor.read_line(&mut line).unwrap();
    serde_json::from_str(&line).unwrap()
}

#[test]
fn first_write_warns_waiting_and_late_editors_until_repaired() {
    let dir = test_session("wait");
    let socket = dir.join("s");
    let input = dir.join("prompt");
    std::fs::write(&input, "first").unwrap();
    let config = parse(
        [
            "--dir",
            dir.to_str().unwrap(),
            "--socket",
            socket.to_str().unwrap(),
            "--ring",
            "--input",
            input.to_str().unwrap(),
            "--input-tag",
            "7",
            "--",
            "cat",
        ]
        .map(String::from)
        .to_vec(),
    )
    .unwrap();
    let (store, _) = open_store(&config).unwrap();
    let listener = listen(&socket).unwrap();
    // Block the first input's status publication. The input must stay
    // pending until repair, even though its ring entry already exists.
    let blocked = dir.join("status.tmp");
    std::fs::create_dir(&blocked).unwrap();
    let mut early = waiting_editor(&socket);
    let writer = std::thread::spawn(move || start_input(&config, listener, store, 0, None));
    assert_eq!(receive(&mut early), json!({"storage":"failing"}));
    let mut late = waiting_editor(&socket);
    assert_eq!(receive(&mut late), json!({"storage":"failing"}));
    assert!(input.exists());
    std::fs::remove_dir(blocked).unwrap();
    let _host = writer.join().unwrap().unwrap();
    assert!(!input.exists());
    for editor in [&mut early, &mut late, &mut waiting_editor(&socket)] {
        assert_eq!(receive(editor)["in"]["romacsRequest"], 7);
        assert!(receive(editor)["attached"].is_number());
    }
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn a_successful_write_with_a_failed_sync_is_not_kept() {
    use std::os::fd::OwnedFd;
    let (writer, reader) = UnixStream::pair().unwrap();
    let file = File::from(OwnedFd::from(writer));
    let mut store = Store::journal(file, PathBuf::new()).unwrap();
    let entry = record(1, "note", "{}");
    assert!(store.keep(&[entry], true).is_err());
    // A socket accepts bytes, but cannot sync them.
    drop(store);
    assert_eq!(receive(&mut BufReader::new(reader))["seq"], 1);
}
