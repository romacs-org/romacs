//! The same open edition across readers, moves and replacements.

use super::*;

#[test]
fn replacing_a_warm_source_with_equal_size_and_mtime_reads_the_new_inode() {
    let engine = Engine::with_workers(1);
    let path = fixture("lease-replaced");
    let read = || {
        let lease = engine.lease(&path, None).expect("lease");
        engine.text(lease.info().id, 1).expect("text")
    };
    assert!(read().contains("Hello World"));
    let other = path.with_extension("new");
    let bytes = String::from_utf8(pdf_bytes()).expect("fixture");
    std::fs::write(&other, bytes.replace("Hello World", "Later World")).expect("rewrite");
    let time = path.metadata().unwrap().modified().unwrap();
    std::fs::File::open(&other).unwrap().set_modified(time).unwrap();
    std::fs::rename(other, &path).expect("replace");
    assert!(read().contains("Later World"));
}

#[test]
fn a_file_rewritten_in_place_leases_afresh() {
    let engine = Engine::with_workers(1);
    let path = fixture("lease-rewritten");
    let before = engine.lease(&path, None).expect("lease").info().id;
    let mut bytes = pdf_bytes();
    bytes.extend_from_slice(b"% rewritten\n");
    std::fs::write(&path, bytes).expect("rewrite");
    assert_ne!(engine.lease(&path, None).expect("lease again").info().id, before);
}

#[test]
fn snapshot_refuses_partial_and_repaired_pdfs() {
    let path = fixture("incomplete");
    let engine = private_engine(1);
    let bytes = pdf_bytes();
    let trailer = bytes.windows(9).position(|w| w == b"startxref").unwrap();
    for cut in [bytes.len() / 2, trailer] {
        std::fs::write(&path, &bytes[..cut]).unwrap();
        assert!(engine.snapshot(&path, None).is_err(), "accepted {cut} bytes");
    }
}

#[test]
fn leaving_removes_every_copy_and_allows_no_later_one() {
    let path = fixture("snapshot-leaving");
    let engine = private_engine(1);
    let held = engine.snapshot(&path, None).unwrap();
    let session = held.file().parent().unwrap().to_path_buf();
    // A worker still copying has made its file, and no reader knows it.
    let mut writer = std::fs::File::create(session.join("copy-Half01.pdf")).unwrap();
    std::io::Write::write_all(&mut writer, b"%PDF-1.7").unwrap();
    engine.shutdown();
    std::io::Write::write_all(&mut writer, b"still running").unwrap();
    assert!(!session.exists());
    assert!(engine.snapshot(&path, None).is_err());
    assert_eq!(engine.text(held.id(), 1), Err(Error::NotOpen(held.id())));
}

#[test]
fn a_cache_cleared_under_the_session_costs_no_later_open_or_reload() {
    let path = fixture("snapshot-cleared");
    let engine = private_engine(1);
    drop(engine.view(&path, None).unwrap());
    let copy = engine.snapshot(&path, None).unwrap();
    std::fs::remove_dir_all(copy.file().parent().unwrap()).unwrap();
    let view = engine.view(&path, None).unwrap();
    assert!(engine.text(view.id(), 1).unwrap().contains("Hello World"));
    assert!(engine.snapshot(&path, None).unwrap().file().exists());
}

#[test]
fn reopening_finds_the_same_edition_warm_and_never_another() {
    let path = fixture("view-again");
    let engine = private_engine(1);
    let read = || {
        let view = engine.view(&path, None).unwrap();
        (view.id(), engine.text(view.id(), 1).unwrap())
    };
    let (first, text) = read();
    assert!(text.contains("Hello World"));
    assert_eq!(read().0, first);
    let later = String::from_utf8(pdf_bytes()).unwrap().replace("Hello World", "Later World");
    let time = path.metadata().unwrap().modified().unwrap();
    std::fs::write(&path, &later).unwrap();
    std::fs::File::options().write(true).open(&path).unwrap().set_modified(time).unwrap();
    assert!(read().1.contains("Later World"));
    replace(&path, &pdf_bytes());
    assert!(read().1.contains("Hello World"));
}

/// Put `bytes` in the place of `path`, as an atomic save does.
fn replace(path: &Path, bytes: &[u8]) {
    let other = path.with_extension("new");
    std::fs::write(&other, bytes).unwrap();
    std::fs::rename(other, path).unwrap();
}

/// A PDF on a file system that cannot clone into the cache.
fn unclonable() -> (tempfile::TempDir, PathBuf, Engine) {
    let dir = if cfg!(target_os = "linux") {
        tempfile::tempdir_in("/dev/shm").unwrap()
    } else {
        tempfile::tempdir().unwrap()
    };
    let path = dir.path().join("book.pdf");
    std::fs::write(&path, pdf_bytes()).unwrap();
    // Force the same fallback on APFS by giving it a non-directory.
    let engine = if cfg!(target_os = "linux") {
        private_engine(1)
    } else {
        Engine::with_cache(1, Some(path.clone()))
    };
    (dir, path, engine)
}

#[test]
fn an_id_never_answers_from_another_edition() {
    let (_dir, path, engine) = unclonable();
    let view = engine.view(&path, None).unwrap();
    let identity = view.identity().to_owned();
    // No worker has opened its own handle yet: it would open the later file.
    let later = String::from_utf8(pdf_bytes()).unwrap().replace("Hello World", "Later World");
    replace(&path, later.as_bytes());
    let text = engine.text(view.id(), 1);
    let page = render_now(&engine, job(view.id(), 1, 60, Priority::Visible));
    // macOS may no longer have a usable path for the unlinked inode.
    if cfg!(target_os = "macos") && text == Err(Error::Changed) {
        assert_eq!(page, Err(Error::Changed));
    } else {
        let text = text.unwrap();
        assert!(text.contains("Hello World") && !text.contains("Later World"));
        page.unwrap();
    }
    assert_eq!(view.identity(), identity);
    let next = engine.view(&path, None).unwrap();
    assert_ne!((next.id(), next.identity()), (view.id(), view.identity()));
    assert!(engine.text(next.id(), 1).unwrap().contains("Later World"));
    engine.labels(next.id()).unwrap();
    std::fs::write(&path, pdf_bytes()).unwrap();
    assert_eq!(engine.text(next.id(), 1), Err(Error::Changed));
    assert_eq!(engine.labels(next.id()), Err(Error::Changed));
    assert_eq!(render_now(&engine, job(next.id(), 1, 60, Priority::Visible)), Err(Error::Changed));
}

#[test]
fn an_answer_nobody_collects_takes_its_copy_along() {
    let cache = tempfile::tempdir().unwrap();
    let engine = Engine::with_cache(1, Some(cache.path().into()));
    let doc = open(&engine, &fixture("uncollected-other"));
    let (ticket, answer) = channel();
    ticket.send(engine.snapshot(&fixture("uncollected"), None).unwrap()).unwrap();
    let file = answer.recv().unwrap().file().to_path_buf();
    ticket.send(engine.snapshot(&fixture("uncollected"), None).unwrap()).unwrap();
    let session = file.parent().unwrap().to_path_buf();
    drop(answer);
    engine.text(doc, 1).unwrap(); // the one worker reaps before it answers
    assert!(!file.exists());
    assert_eq!(std::fs::read_dir(session).unwrap().count(), 1, "only the lock");
}

#[test]
fn a_copy_lives_through_its_last_queued_reader() {
    let path = fixture("snapshot");
    let Held { engine, doc, release } = held("deferred");
    let copy = engine.snapshot(&path, None).unwrap();
    let file = copy.file().to_path_buf();
    let view = engine.view(&file, None).unwrap();
    assert_eq!((view.id(), view.file()), (copy.id(), copy.file()));
    std::fs::write(&path, b"being rebuilt").unwrap();
    drop(copy);
    let (pixels, result) = channel();
    engine.render(job(view.id(), 3, 300, Priority::Ahead), Box::new(move |p| pixels.send(p).unwrap()));
    let (tx, rx) = channel();
    let _job = engine.search_pages(view.id(), &[2], "Target", move |_, hits| tx.send(hits).unwrap());
    drop(view);
    assert!(file.exists(), "a queued reader still needs the file");
    release.send(()).unwrap();
    drain(&engine, doc);
    assert!(!rx.recv_timeout(WAIT).unwrap().unwrap().is_empty());
    assert_eq!(result.recv_timeout(WAIT).unwrap().unwrap().height, 400);
    engine.text(doc, 1).unwrap();
    assert!(!file.exists());
    assert_eq!(std::fs::read(path).unwrap(), b"being rebuilt");
}

#[test]
fn an_ordinary_view_can_fall_back_but_a_replacement_needs_a_complete_trailer() {
    let path = fixture("padded");
    let engine = private_engine(1);
    let mut bytes = pdf_bytes();
    bytes.extend_from_slice(b"\0\0printer job ends here");
    std::fs::write(&path, &bytes).unwrap();
    assert!(engine.snapshot(&path, None).is_ok());
    let trailer = bytes.windows(9).position(|w| w == b"startxref").unwrap();
    bytes.truncate(trailer);
    bytes.extend_from_slice(b"startxref\n9999999\n%%EOF");
    std::fs::write(&path, bytes).unwrap();
    assert!(engine.snapshot(&path, None).is_err());
    let view = engine.view(&path, None).unwrap();
    assert!(!view.is_private());
    assert_eq!(view.info().pages, 3);
}

#[test]
fn first_view_uses_the_public_source_when_cloning_is_unavailable() {
    let (_dir, path, engine) = unclonable();
    let view = engine.view(&path, None).unwrap();
    assert!(!view.is_private());
    assert_eq!(view.id(), engine.lease(view.file(), None).unwrap().info().id);
    drop(view);
    assert_eq!(std::fs::read(&path).unwrap(), pdf_bytes());
}

#[test]
fn same_volume_clone_keeps_the_original_bytes_private() {
    use std::os::unix::fs::PermissionsExt;
    let path = fixture("same-volume");
    let engine = Engine::with_cache(1, Some(path.parent().unwrap().into()));
    let edition = engine.view(&path, None).unwrap();
    if edition.is_private() {
        assert_ne!(edition.file(), path);
        assert_eq!(edition.file().metadata().unwrap().permissions().mode() & 0o777, 0o600);
        replace(&path, b"being rebuilt");
        assert!(engine.text(edition.id(), 1).unwrap().contains("Hello World"));
        let file = edition.file().to_path_buf();
        drop(edition);
        engine.text(open(&engine, &fixture("clone-join")), 1).unwrap();
        assert!(!file.exists());
    } else {
        assert_eq!(edition.file().canonicalize().unwrap(), path.canonicalize().unwrap());
        replace(&path, b"being rebuilt");
        assert!(engine.text(edition.id(), 1).unwrap().contains("Hello World"));
    }
}

#[test]
fn a_new_worker_reads_the_open_file_after_chmod_and_move() {
    use std::os::unix::fs::PermissionsExt;
    let (_dir, path, engine) = unclonable();
    let view = engine.view(&path, None).unwrap();
    let mode = path.metadata().unwrap().permissions().mode();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(mode ^ 0o100)).unwrap();
    assert!(engine.check(view.id()).is_ok());
    let moved = path.with_extension("moved");
    std::fs::rename(&path, &moved).unwrap();
    assert!(engine.text(view.id(), 2).unwrap().contains("Target page"));
    let mtime = moved.metadata().unwrap().modified().unwrap();
    let later = String::from_utf8(pdf_bytes()).unwrap().replace("Hello World", "Later World");
    std::fs::write(&moved, later).unwrap();
    std::fs::File::open(&moved).unwrap().set_modified(mtime).unwrap();
    assert_eq!(engine.text(view.id(), 1), Err(Error::Changed));
}

#[test]
fn workers_recognize_a_namespaced_fb2_by_its_extension() {
    let (_dir, pdf, engine) = unclonable();
    let path = pdf.with_extension("fb2");
    std::fs::write(&path, concat!(
        "<?xml version='1.0' encoding='utf-8'?>",
        "<fb:FictionBook xmlns:fb='http://www.gribuser.ru/xml/fictionbook/2.0'>",
        "<body><section><p>First chapter</p></section></body></fb:FictionBook>",
    )).unwrap();
    let book = engine.view(&path, None).unwrap();
    assert!(engine.text(book.id(), 1).unwrap().contains("First chapter"));
    render_now(&engine, job(book.id(), 1, 120, Priority::Visible)).unwrap();
}
