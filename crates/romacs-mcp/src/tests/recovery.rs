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
