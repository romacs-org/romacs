//! Continue a synthetic Lisp session across ten fresh processes. Start with
//! a normal permanent image, then mutate it to hold collectible session data.
use super::{Command, Duration, Vm, WORLD, arena, ask, eval, pass};
use romacs_record::channel::{receive, send_all};
use romacs_vm::world::image::{self, resume};
use rustix::fs::{MemfdFlags, SealFlags, fcntl_add_seals, fcntl_get_seals, memfd_create};
use std::fs::File;
use std::os::fd::{AsFd, OwnedFd};
use std::os::unix::net::UnixStream;
use std::process::Stdio;

const HOP: &str = "ROMACS_TEST_RESUME_HOP";
const LAST: u8 = 11;

fn seals() -> SealFlags {
    SealFlags::WRITE | SealFlags::SHRINK | SealFlags::GROW | SealFlags::SEAL
}

fn read_image(socket: &UnixStream) -> File {
    let mut fds = Vec::new();
    assert_eq!(receive(socket, &mut [0], &mut fds).unwrap(), 1);
    assert_eq!(fds.len(), 1);
    File::from(fds.remove(0))
}

#[test]
fn collectible_session() {
    if let Ok(hop) = std::env::var(HOP) {
        let socket = UnixStream::from(std::io::stdin().as_fd().try_clone_to_owned().unwrap());
        run(&socket, hop.parse().unwrap());
        return;
    }
    let mut previous: Option<File> = None;
    for hop in 0..=LAST {
        let (parent, child) = UnixStream::pair().unwrap();
        if let Some(file) = previous.take() {
            send_all(&parent, &[hop], &[file.as_fd()]).unwrap();
        }
        let output = Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "resume::collectible_session", "--nocapture", "--test-threads=1"])
            .env(HOP, hop.to_string())
            .stdin(Stdio::from(OwnedFd::from(child)))
            .output().unwrap();
        assert!(output.status.success(), "hop {hop}: {}{}", String::from_utf8_lossy(&output.stdout),
                String::from_utf8_lossy(&output.stderr));
        if hop < LAST { previous = Some(read_image(&parent)); }
    }
}

fn base(socket: &UnixStream) {
    let dir = tempfile::tempdir().unwrap();
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    eval(&mut vm, "(setq holder (list nil) table (make-hash-table) finalized 0)");
    ask(&mut vm, dir.path());
    let (_, image) = pass(&mut vm, Duration::from_millis(1));
    let file = File::open(image.image.file().expect("Linux writes live images as files")).unwrap();
    let key = romacs_vm::world::save::live_key(&WORLD, 1);
    assert_eq!(arena::image_key(&file), Some(key));
    send_all(socket, &[0], &[file.as_fd()]).unwrap();
}

fn run(socket: &UnixStream, hop: u8) {
    if hop == 0 { return base(socket); }
    let file = read_image(socket);
    if hop > 1 {
        assert!(fcntl_get_seals(&file).unwrap().contains(seals()));
    }
    assert_eq!(arena::adopt(&file), arena::Restore::Mapped);
    let mut vm = if hop == 1 {
        let key = romacs_vm::world::save::live_key(&WORLD, 1);
        assert!(resume::restore(&key).is_err());
        let (mut vm, ()) = image::restore(&key).unwrap();
        vm.live_reinit();
        eval(&mut vm, r#"(progn
          (set-buffer (get-buffer-create "draft"))
          (insert "x")
          (setq view (make-indirect-buffer (current-buffer) "view")
                pos (copy-marker 2) span (make-overlay 1 2)
                next (let ((n 0)) (lambda () (setq n (1+ n))))
                weak (make-hash-table :weakness 'key))
          (setcar holder (list 42))
          (puthash 'edge (list 43) table))"#);
        vm
    } else {
        assert!(image::restore::<()>(&[hop - 1; 32]).is_err());
        assert!(resume::restore(&[0; 32]).is_err());
        let mut vm = resume::restore(&[hop - 1; 32]).unwrap();
        reclaim(&mut vm, hop);
        vm
    };
    assert_eq!(eval(&mut vm, "(funcall next)"), hop.to_string());
    if hop == LAST { return; }
    if hop == 1 { check_abort(&mut vm); }
    eval(&mut vm, r#"(progn (goto-char 1) (insert "a")
        (setq bulk (make-list 20000 t) fin (make-finalizer (lambda () (setq finalized (1+ finalized)))))
        (puthash bulk t weak))"#);
    if hop == 1 {
        vm.set_gc_verify(false);
        eval(&mut vm, "(setq gap (make-list 12000 nil) survivor (list t) gap nil)");
        let before = resume::cons_slots(&vm);
        eval(&mut vm, "(garbage-collect)");
        assert!(resume::cons_slots(&vm).1 >= 10000, "{before:?} -> {:?}", resume::cons_slots(&vm));
    }
    let output = capture(&vm, [hop; 32]);
    fcntl_add_seals(&output, seals()).unwrap();
    send_all(socket, &[hop], &[output.as_fd()]).unwrap();
}

fn reclaim(vm: &mut Vm, hop: u8) {
    assert_eq!(eval(vm, "(list (hash-table-count weak) (length bulk))"), "(1 20000)");
    if hop == 2 {
        let (slots, unused) = resume::cons_slots(vm);
        assert!(unused >= 9000);
        eval(vm, "(setq reused (make-list 4000 t))");
        let (after, left) = resume::cons_slots(vm);
        assert_eq!(after, slots);
        assert!(left + 4000 <= unused);
    }
    vm.set_gc_verify(true);
    let occupied = vm.heap_stats().live_objects;
    eval(vm, "(progn (setq bulk nil fin nil) (garbage-collect) (garbage-collect))");
    vm.collect_compacting();
    assert!(vm.heap_stats().live_objects + 19000 < occupied);
    assert_eq!(eval(vm, "(list (hash-table-count weak) finalized (car holder) (gethash 'edge table)
                            (marker-position pos) (overlay-end span) (with-current-buffer view (buffer-size)))"),
               format!("(0 {} (42) (43) {} {} {hop})", hop - 1, hop + 1, hop + 1));
}

fn destination() -> File {
    File::from(memfd_create(c"session", MemfdFlags::CLOEXEC | MemfdFlags::ALLOW_SEALING).unwrap())
}

fn check_abort(vm: &mut Vm) {
    let root = vm.eval_source("(list 1)").unwrap().root();
    assert!(resume::capture(vm, destination(), WORLD, Duration::ZERO, || false).is_err());
    drop(root);
    let mut polls = 0;
    let result = resume::capture(vm, destination(), WORLD, Duration::ZERO, || {
        polls += 1;
        polls == 2
    });
    assert_eq!(result.unwrap_err(), "cancelled during copy");
}

fn capture(vm: &Vm, key: [u8; 32]) -> File {
    let start = std::time::Instant::now();
    loop {
        match resume::capture(vm, destination(), key, Duration::from_millis(1), || false) {
            Ok(file) => return file,
            Err(why) => {
                assert!(why.starts_with("another pass") && start.elapsed() < Duration::from_secs(10), "{why}");
                std::thread::sleep(Duration::from_millis(5));
            }
        }
    }
}
