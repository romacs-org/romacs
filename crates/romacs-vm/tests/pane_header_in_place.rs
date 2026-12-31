//! A pane header follows changes its text alone does not tell: a segment
//! list changed in place and a string's reserved keys, on a window-system
//! frame of 1216x876 pixels and 10x25 cells.
use romacs_layout_input::{PaneHeaderSnapshot, PaneHeaders};
use romacs_vm::Vm;
include!("support/eval_ok.rs");
#[path = "support/gui_probe.rs"]
#[expect(dead_code, reason = "uses the session, not the probe runner")]
mod gui_probe;

fn session() -> Vm {
    let mut vm = gui_probe::gnu_session();
    eval(&mut vm, "(modify-frame-parameters nil '((romacs-pane-header . pill)))");
    vm
}

/// The first pane's header and its frame's.
fn header(vm: &mut Vm) -> (PaneHeaderSnapshot, PaneHeaders) {
    let all = vm.frame_snapshot(1216, 876).unwrap().pane_headers.expect("pane headers");
    (all.headers.iter().find(|h| h.x == 0).expect("the left pane's").clone(), all)
}

/// The first pane's header as painted: its text, each run's colour and
/// each segment's name and place.
fn painted(vm: &mut Vm) -> String {
    let (header, all) = header(vm);
    let colours: Vec<_> = header.text.face_runs.iter().map(|r| (r.bytes.clone(), all.faces[r.face.0 as usize].foreground)).collect();
    let places: Vec<_> = header.marks.segments.iter().map(|s| (&s.name, s.bytes.clone())).collect();
    format!("{:?} {colours:?} {places:?}", header.text.utf8)
}

/// Each kind of field shows at once, as in a list parsed afresh, and so
/// does a value that is no list, or none at all.
#[test]
fn a_segment_changed_in_place_shows_at_once() {
    let mut vm = session();
    eval(&mut vm, r##"(progn
        (defface romacs-test-one '((t :foreground "#112233")) "A.")
        (defface romacs-test-two '((t :foreground "#445566")) "B.")
        (setq one "first-value" two "other-value" low (make-string 60 ?l) high (make-string 60 ?h)
              seg (list (copy-sequence "λit") 'buffer-name 'right-align
                        (list 'named :var 'one :face 'romacs-test-one)
                        (list 'low :var 'low :priority 20) (list 'high :var 'high :priority 30))
              romacs-pane-header-segments seg))"##);
    let mut before = painted(&mut vm);
    for change in [
        "(aset (car seg) 1 ?o)",
        "(setcar (cdr seg) 'major-mode)",
        "(setcar (nth 3 seg) 'renamed)",
        "(setcar (nthcdr 2 (nth 3 seg)) 'two)",
        "(setcar (nthcdr 4 (nth 3 seg)) 'romacs-test-two)",
        "(setcar (nthcdr 4 (nth 4 seg)) 40)",
        "(progn (setcar (nthcdr 4 (nth 4 seg)) most-negative-fixnum) (setcar (nthcdr 4 (nth 5 seg)) 0))",
        "(progn (setcar (nthcdr 4 (nth 4 seg)) 0) (setcar (nthcdr 4 (nth 5 seg)) most-negative-fixnum))",
        "(let ((first (car seg))) (setcar seg (cadr seg)) (setcar (cdr seg) first))",
        "(setcdr (nthcdr 3 seg) nil)",
        "(setq romacs-pane-header-segments t)",
        "(makunbound 'romacs-pane-header-segments)",
    ] {
        eval(&mut vm, change);
        let after = painted(&mut vm);
        assert_ne!(after, before, "{change}");
        eval(&mut vm, "(setq romacs-pane-header--spec-epoch (1+ (if (boundp 'romacs-pane-header--spec-epoch) romacs-pane-header--spec-epoch 0)))");
        assert_eq!(after, painted(&mut vm), "{change}: a fresh parse");
        before = after;
    }
}

/// Keys a header line marks `romacs-pane-reserve` outlast the ones before
/// them in a narrow pane, though its characters stay the same.
#[test]
fn keys_reserved_alone_show_at_once() {
    let mut vm = session();
    eval(&mut vm, r#"(progn (split-window-right 40)
        (setq romacs-pane-header-segments '(tab right-align header-line))
        (setq-local header-line-format "RET open · e edit · g refresh · x execute · ? keys"))"#);
    let shown = |vm: &mut Vm| header(vm).0.text.utf8;
    let plain = shown(&mut vm);
    assert!(!plain.contains("? keys"), "{plain}");
    eval(&mut vm, r#"(setq-local header-line-format
        (concat (substring header-line-format 0 -6) (propertize "? keys" 'romacs-pane-reserve t)))"#);
    let reserved = shown(&mut vm);
    assert!(reserved.ends_with("? keys"), "{reserved}");
    eval(&mut vm, "(setq-local header-line-format (substring-no-properties header-line-format))");
    assert_eq!(shown(&mut vm), plain);
}
