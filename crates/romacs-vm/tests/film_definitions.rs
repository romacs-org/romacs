//! What a window shows of `define-film`'s films, defined over and over.
use romacs_vm::Vm;
include!("support/eval_ok.rs");
#[path = "support/gui_probe.rs"]
#[expect(dead_code, reason = "uses the session, not the probe runner")]
mod gui_probe;

/// The columns of the films the first window shows.
fn shown(vm: &mut Vm) -> Vec<u32> {
    let frame = vm.frame_snapshot(1216, 876).unwrap();
    frame.windows[0].snapshot.films.iter().map(|run| run.film.columns()).collect()
}

/// A film defined again shows at the next redisplay, also when its
/// definition has the memory of one that a collection freed.
#[test]
fn a_window_shows_the_film_last_defined() {
    let mut vm = gui_probe::gnu_session();
    eval(&mut vm, "(progn (require 'romacs-film) (erase-buffer) (insert \"x\" (propertize \"......\" 'romacs-film 'wave) \"y\"))");
    for round in 0..60 {
        let columns = 1 + round % 4;
        eval(&mut vm, "(progn (put 'wave 'romacs-film nil) (garbage-collect))");
        eval(&mut vm, &format!("(define-film 'wave :columns {columns} :frames '((60 \"{}\")))", &"0f8a"[..columns]));
        assert_eq!(shown(&mut vm), [u32::try_from(columns).unwrap()], "round {round}");
    }
}

/// A collection leaves a window the films it has, so that nothing compares
/// a large one sample by sample.
#[test]
fn a_collection_keeps_a_window_s_films() {
    let mut vm = gui_probe::gnu_session();
    eval(&mut vm, "(progn (require 'romacs-film) (define-film 'wave :columns 1 :frames '((60 \"f\"))) (erase-buffer) (insert (propertize \"..\" 'romacs-film 'wave)))");
    let mut film = |form: &str| {
        eval(&mut vm, form);
        vm.frame_snapshot(1216, 876).unwrap().windows[0].snapshot.films[0].film.clone()
    };
    let first = film("nil");
    for _ in 0..3 {
        assert!(std::sync::Arc::ptr_eq(&first, &film("(progn (garbage-collect) (insert \"a\"))")));
    }
}
