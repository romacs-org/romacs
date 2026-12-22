use super::*;
use std::time::Instant;

fn rec(wd: i32, mask: u32, cookie: u32, name: &[u8]) -> Record {
    Record { wd, mask, cookie, name: name.to_vec() }
}

fn file_spec(dir: &[u8], name: &[u8], change: bool, attributes: bool, client: Client) -> Spec {
    Spec { target: Target::File { dir: dir.to_vec(), name: name.to_vec() }, change, attributes, client }
}

fn dir_spec(dir: &[u8], change: bool, attributes: bool, client: Client) -> Spec {
    Spec { target: Target::Directory(dir.to_vec()), change, attributes, client }
}

#[test]
fn routes_by_name_and_ignores_unwatched_siblings() {
    let mut table = Table::default();
    let w1 = table.add(1, 10, request_mask(true, true), file_spec(b"/d", b"a.txt", true, true, Client::Buffer));
    let w2 = table.add(2, 10, request_mask(true, true), file_spec(b"/d", b"b.txt", true, true, Client::Buffer));
    assert!(table.needed_kernel_mask(b"/d", true, true).is_none());

    let t0 = Instant::now();
    let (mut out, mut rm) = (Vec::new(), Vec::new());
    table.route(&[rec(10, IN_CREATE, 0, b"sib.log"), rec(10, IN_MODIFY, 0, b"sib.log")], t0, &mut out, &mut rm);
    assert!(out.is_empty());
    assert!(rm.is_empty());

    table.route(&[rec(10, IN_MODIFY, 0, b"a.txt")], t0, &mut out, &mut rm);
    assert_eq!(out, vec![Delivery {
        id: w1, action: Action::Changed, file: b"/d/a.txt".to_vec(), file1: None, client: Client::Buffer,
    }]);
    assert!(table.valid(w1) && table.valid(w2));
}

#[test]
fn save_by_temp_file_and_rename_delivers_one_event_to_target() {
    let mut table = Table::default();
    let target = table.add(1, 1, request_mask(true, true), file_spec(b"/d", b"f0.txt", true, true, Client::Buffer));
    for i in 1..50u64 {
        let name = format!("f{i}.txt");
        table.add(i + 1, 1, request_mask(true, true), file_spec(b"/d", name.as_bytes(), true, true, Client::Buffer));
    }

    let t0 = Instant::now();
    let (mut out, mut rm) = (Vec::new(), Vec::new());
    table.route(&[
        rec(1, IN_CREATE, 0, b"f0.txt.tmp"),
        rec(1, IN_MODIFY, 0, b"f0.txt.tmp"),
        rec(1, IN_MOVED_FROM, 77, b"f0.txt.tmp"),
        rec(1, IN_MOVED_TO, 77, b"f0.txt"),
    ], t0, &mut out, &mut rm);

    assert_eq!(out, vec![Delivery {
        id: target,
        action: Action::Renamed,
        file: b"/d/f0.txt.tmp".to_vec(),
        file1: Some(b"/d/f0.txt".to_vec()),
        client: Client::Buffer,
    }]);
    assert!(rm.is_empty());
    assert!(table.valid(target));
    assert!(table.deadline().is_none());
}

#[test]
fn rename_pairs_across_watched_dirs_and_unpaired_sides() {
    let mut table = Table::default();
    let d1 = table.add(1, 1, request_mask(true, false), dir_spec(b"/d1", true, false, Client::Callback));
    let d2 = table.add(2, 2, request_mask(true, false), dir_spec(b"/d2", true, false, Client::Callback));

    let t0 = Instant::now();
    let (mut out, mut rm) = (Vec::new(), Vec::new());
    // Cross-directory paired rename delivers to both watches once.
    table.route(&[rec(1, IN_MOVED_FROM, 5, b"x"), rec(2, IN_MOVED_TO, 5, b"y")], t0, &mut out, &mut rm);
    assert_eq!(out.len(), 2);
    assert_eq!(out[0], Delivery {
        id: d1, action: Action::Renamed, file: b"/d1/x".to_vec(), file1: Some(b"/d2/y".to_vec()), client: Client::Callback,
    });
    assert_eq!(out[1], Delivery {
        id: d2, action: Action::Renamed, file: b"/d1/x".to_vec(), file1: Some(b"/d2/y".to_vec()), client: Client::Callback,
    });

    // Unpaired moved-to becomes created.
    out.clear();
    table.route(&[rec(2, IN_MOVED_TO, 6, b"z")], t0, &mut out, &mut rm);
    assert_eq!(out, vec![Delivery {
        id: d2, action: Action::Created, file: b"/d2/z".to_vec(), file1: None, client: Client::Callback,
    }]);

    // Unpaired moved-from expires after RENAME_DEADLINE as deleted.
    out.clear();
    table.route(&[rec(1, IN_MOVED_FROM, 7, b"gone")], t0, &mut out, &mut rm);
    assert!(out.is_empty());
    assert_eq!(table.deadline(), Some(t0 + RENAME_DEADLINE));
    table.expire(t0 + RENAME_DEADLINE, &mut out, &mut rm);
    assert_eq!(out, vec![Delivery {
        id: d1, action: Action::Deleted, file: b"/d1/gone".to_vec(), file1: None, client: Client::Callback,
    }]);
    assert!(table.deadline().is_none());
}

#[test]
fn stop_rule_keeps_backup_rename_and_stops_normal_rename_or_delete() {
    let mut table = Table::default();
    let w = table.add(1, 1, request_mask(true, false), file_spec(b"/d", b"a", true, false, Client::Callback));
    let t0 = Instant::now();
    let (mut out, mut rm) = (Vec::new(), Vec::new());

    // Rename to backup keeps watch alive.
    table.route(&[rec(1, IN_MOVED_FROM, 1, b"a"), rec(1, IN_MOVED_TO, 1, b"a~")], t0, &mut out, &mut rm);
    assert_eq!(out.len(), 1);
    assert_eq!(out[0].action, Action::Renamed);
    assert!(table.valid(w));
    assert!(rm.is_empty());

    // Rename to non-backup stops watch and removes directory wd.
    out.clear();
    table.route(&[rec(1, IN_MOVED_FROM, 2, b"a"), rec(1, IN_MOVED_TO, 2, b"b")], t0, &mut out, &mut rm);
    assert_eq!(out.iter().map(|d| d.action).collect::<Vec<_>>(), vec![Action::Renamed, Action::Stopped]);
    assert!(!table.valid(w));
    assert_eq!(rm, vec![1]);
}

#[test]
fn dir_move_self_stops_file_and_dir_watches() {
    let mut table = Table::default();
    let wf = table.add(1, 10, request_mask(true, true), file_spec(b"/d", b"a.txt", true, true, Client::Buffer));
    let wd = table.add(2, 10, request_mask(true, false), dir_spec(b"/d", true, false, Client::Callback));
    let t0 = Instant::now();
    let (mut out, mut rm) = (Vec::new(), Vec::new());

    table.route(&[rec(10, IN_MOVE_SELF, 0, b"")], t0, &mut out, &mut rm);
    assert!(!table.valid(wf));
    assert!(!table.valid(wd));
    assert!(table.is_empty());
    assert_eq!(rm, vec![10]);
    assert!(out.iter().any(|d| d.id == wf && d.action == Action::Stopped && d.file == b"/d/a.txt"));
    assert_eq!(
        out.iter().filter(|d| d.id == wd).map(|d| d.action).collect::<Vec<_>>(),
        vec![Action::Deleted, Action::Stopped]
    );
}

#[test]
fn attribute_only_watch_ignores_delete_and_in_ignored_stops_all() {
    let mut table = Table::default();
    let w_attr = table.add(1, 1, request_mask(false, true), file_spec(b"/d", b"a", false, true, Client::Callback));
    let t0 = Instant::now();
    let (mut out, mut rm) = (Vec::new(), Vec::new());

    table.route(&[rec(1, IN_ATTRIB, 0, b"a"), rec(1, IN_DELETE, 0, b"a")], t0, &mut out, &mut rm);
    assert_eq!(out.iter().map(|d| d.action).collect::<Vec<_>>(), vec![Action::AttributeChanged]);
    assert!(table.valid(w_attr));

    // IN_IGNORED stops all remaining watches without asking to rm_watch.
    out.clear();
    table.route(&[rec(1, IN_IGNORED, 0, b"")], t0, &mut out, &mut rm);
    assert_eq!(out.iter().map(|d| d.action).collect::<Vec<_>>(), vec![Action::Stopped]);
    assert!(!table.valid(w_attr));
    assert!(rm.is_empty());
}

#[test]
fn overflow_emits_rescan_after_earlier_events_and_invalidate_dir_stops_dead() {
    let mut table = Table::default();
    let wf = table.add(1, 1, request_mask(true, true), file_spec(b"/d", b"a", true, true, Client::Buffer));
    let wd = table.add(2, 1, request_mask(true, false), dir_spec(b"/d", true, false, Client::Buffer));
    let wc = table.add(3, 1, request_mask(true, true), file_spec(b"/d", b"a", true, true, Client::Callback));
    let t0 = Instant::now();
    let (mut out, mut rm) = (Vec::new(), Vec::new());

    // Earlier event in the same batch must not suppress Overflow for wf or wd.
    table.route(&[rec(1, IN_MODIFY, 0, b"a"), rec(-1, IN_Q_OVERFLOW, 0, b"")], t0, &mut out, &mut rm);
    assert!(out.iter().any(|d| d.id == wf && d.action == Action::Overflow));
    assert!(out.iter().any(|d| d.id == wd && d.action == Action::Overflow));
    assert!(!out.iter().any(|d| d.id == wc && d.action == Action::Overflow));

    // Folding across queues must keep Overflow even after an earlier Changed.
    let mut queued = vec![Delivery {
        id: wd, action: Action::Changed, file: b"/d/a".to_vec(), file1: None, client: Client::Buffer,
    }];
    push_delivery(
        &mut queued,
        Delivery { id: wd, action: Action::Overflow, file: b"/d".to_vec(), file1: None, client: Client::Buffer },
        true,
    );
    assert_eq!(queued.len(), 2);
    assert_eq!(queued[1].action, Action::Overflow);

    // Invalidating a dead dir after overflow drops its Overflow and emits Stopped for all watches.
    table.invalidate_dir(1, true, &mut out, &mut rm);
    assert!(!table.valid(wf) && !table.valid(wd) && !table.valid(wc));
    assert!(!out.iter().any(|d| d.action == Action::Overflow));
    assert_eq!(out.iter().filter(|d| d.action == Action::Stopped).count(), 3);
    assert_eq!(rm, vec![1]);
}

#[test]
fn remove_cancels_pending_rename_and_refcounts_directory() {
    let mut table = Table::default();
    let w1 = table.add(1, 1, request_mask(true, false), dir_spec(b"/d", true, false, Client::Callback));
    let w2 = table.add(2, 1, request_mask(true, false), file_spec(b"/d", b"x", true, false, Client::Callback));
    let t0 = Instant::now();
    let (mut out, mut rm) = (Vec::new(), Vec::new());

    table.route(&[rec(1, IN_MOVED_FROM, 9, b"y")], t0, &mut out, &mut rm);
    assert!(out.is_empty());
    assert!(table.deadline().is_some());

    let (rm1, pending1, deadline_changed1) = table.remove(w1);
    assert_eq!(rm1, Some(1));
    assert!(table.has_dir(1), "the file watch still needs the directory");
    assert!(deadline_changed1);
    assert!(table.deadline().is_none());
    let pending1 = pending1.expect("pending moved-from flushed as deleted");
    assert_eq!(pending1.action, Action::Deleted);
    assert_eq!(pending1.file, b"/d/y");

    let (rm2, pending2, deadline_changed2) = table.remove(w2);
    assert_eq!(rm2, Some(1));
    assert!(!table.has_dir(1));
    assert!(pending2.is_none());
    assert!(!deadline_changed2);
    assert!(table.is_empty());
}

#[test]
fn unmount_stops_dir_and_file_watches_without_spurious_delete() {
    const IN_ISDIR: u32 = 0x4000_0000;
    let t0 = Instant::now();

    for (records, expect_rm) in [
        (vec![rec(10, IN_UNMOUNT, 0, b"")], vec![10]),
        (vec![rec(10, IN_UNMOUNT | IN_ISDIR, 0, b"")], vec![10]),
        (vec![rec(10, IN_UNMOUNT, 0, b""), rec(10, IN_IGNORED, 0, b"")], vec![10]),
        (vec![rec(10, IN_UNMOUNT | IN_IGNORED, 0, b"")], vec![]),
    ] {
        let mut table = Table::default();
        let wf = table.add(1, 10, request_mask(true, true), file_spec(b"/d", b"a.txt", true, true, Client::Buffer));
        let wd = table.add(2, 10, request_mask(true, true), dir_spec(b"/d", true, true, Client::Callback));
        let (mut out, mut rm) = (Vec::new(), Vec::new());

        table.route(&records, t0, &mut out, &mut rm);
        assert!(!table.valid(wf) && !table.valid(wd) && table.is_empty());
        assert_eq!(rm, expect_rm);
        assert_eq!(
            out.iter().filter(|d| d.id == wf).map(|d| (d.action, d.file.as_slice())).collect::<Vec<_>>(),
            vec![(Action::Stopped, b"/d/a.txt".as_slice())]
        );
        assert_eq!(
            out.iter().filter(|d| d.id == wd).map(|d| (d.action, d.file.as_slice())).collect::<Vec<_>>(),
            vec![(Action::Stopped, b"/d".as_slice())]
        );
    }
}

#[test]
fn unmount_flushes_pending_rename() {
    let t0 = Instant::now();

    // Pending rename is flushed as Deleted before unmount emits Stopped.
    let mut table = Table::default();
    let wd = table.add(1, 10, request_mask(true, false), dir_spec(b"/d", true, false, Client::Callback));
    let (mut out, mut rm) = (Vec::new(), Vec::new());
    table.route(&[rec(10, IN_MOVED_FROM, 7, b"x"), rec(10, IN_UNMOUNT, 0, b"")], t0, &mut out, &mut rm);
    assert_eq!(
        out.iter().map(|d| (d.action, d.file.as_slice())).collect::<Vec<_>>(),
        vec![(Action::Deleted, b"/d/x".as_slice()), (Action::Stopped, b"/d".as_slice())]
    );
    assert!(!table.valid(wd) && table.is_empty());
    assert_eq!(rm, vec![10]);

}

#[test]
fn deletion_or_move_takes_precedence_over_unmount() {
    let t0 = Instant::now();
    for (mask, expect_rm) in [
        (IN_DELETE_SELF, vec![10]),
        (IN_DELETE_SELF | IN_IGNORED, vec![]),
        (IN_DELETE_SELF | IN_UNMOUNT, vec![10]),
        (IN_MOVE_SELF | IN_UNMOUNT, vec![10]),
    ] {
        let mut table = Table::default();
        let wf = table.add(1, 10, request_mask(true, false), file_spec(b"/d", b"a", true, false, Client::Buffer));
        let wd = table.add(2, 10, request_mask(true, false), dir_spec(b"/d", true, false, Client::Callback));
        let wa = table.add(3, 10, request_mask(false, true), dir_spec(b"/d", false, true, Client::Callback));
        let (mut out, mut rm) = (Vec::new(), Vec::new());

        table.route(&[rec(10, mask, 0, b"")], t0, &mut out, &mut rm);
        assert!(table.is_empty());
        assert_eq!(rm, expect_rm);
        assert_eq!(out.iter().filter(|d| d.id == wf).map(|d| d.action).collect::<Vec<_>>(), vec![Action::Stopped]);
        assert_eq!(
            out.iter().filter(|d| d.id == wd).map(|d| d.action).collect::<Vec<_>>(),
            vec![Action::Deleted, Action::Stopped]
        );
        assert_eq!(out.iter().filter(|d| d.id == wa).map(|d| d.action).collect::<Vec<_>>(), vec![Action::Stopped]);
    }
}
