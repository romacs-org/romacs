//! Transfer-mechanics tests for the data-control reader.  The MIME policy it
//! shares with the other backends is tested in `text_policy_test.rs`.

use super::*;

#[test]
fn transfer_reads_until_the_owner_closes_its_end() {
    use std::io::Write;
    let (mut reader, mut writer) = std::io::pipe().unwrap();
    let owner = std::thread::spawn(move || {
        writer.write_all(b"first ").unwrap();
        std::thread::sleep(Duration::from_millis(20));
        writer.write_all(b"second").unwrap();
    });
    let bytes = read_to_end_before(&mut reader, Instant::now() + Duration::from_secs(5), usize::MAX).unwrap();
    owner.join().unwrap();
    assert_eq!(bytes.as_deref(), Some(&b"first second"[..]));
}

#[test]
fn stalled_selection_owner_times_out() {
    let (mut reader, writer) = std::io::pipe().unwrap();
    let started = Instant::now();
    let result = read_to_end_before(&mut reader, started + Duration::from_millis(50), usize::MAX);
    assert_eq!(result, Err("data-control transfer timed out".to_owned()));
    assert!(started.elapsed() < Duration::from_secs(2));
    drop(writer);
}

#[test]
fn transfer_stops_once_the_limit_is_passed_without_waiting_for_eof() {
    use std::io::Write;
    let (mut reader, mut writer) = std::io::pipe().unwrap();
    writer.write_all(&[7_u8; 64]).unwrap();
    // The writer stays open: a bounded read must not wait for the owner.
    let started = Instant::now();
    let bytes = read_to_end_before(&mut reader, started + Duration::from_secs(5), 16).unwrap();
    assert_eq!(bytes, None);
    assert!(started.elapsed() < Duration::from_secs(2));
    drop(writer);
}

#[test]
fn transfer_at_exactly_the_limit_is_kept() {
    use std::io::Write;
    let (mut reader, mut writer) = std::io::pipe().unwrap();
    writer.write_all(&[1, 2, 3, 4]).unwrap();
    drop(writer);
    let bytes = read_to_end_before(&mut reader, Instant::now() + Duration::from_secs(5), 4).unwrap();
    assert_eq!(bytes, Some(vec![1, 2, 3, 4]));
}
