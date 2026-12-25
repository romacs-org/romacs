//! --loadup's file arguments are visited as startup.el's
//! `process-file-arg` visits them, through GNU's `find-file-noselect`:
//! uniquify names two notes.org by their directories and each file joins
//! `file-name-history`.
#[path = "../../romacs-vm/tests/support/fast_tempdir.rs"]
mod fast_tempdir;
#[path = "support/evaluator.rs"]
mod evaluator;
use fast_tempdir::fast_tempdir;
use evaluator::on_evaluator;
use romacs_vm_gui::startup;
use romacs_vm::Vm;
#[path = "support/home.rs"]
mod home;

#[test]
fn loadup_file_arguments_visit_through_gnus_find_file() {
    let temp = fast_tempdir("loadup-args-");
    let root = temp.path().to_path_buf();
    let files: Vec<std::path::PathBuf> = ["a", "b"].iter().map(|dir| {
        std::fs::create_dir_all(root.join(dir)).unwrap();
        let file = root.join(dir).join("notes.org");
        std::fs::write(&file, format!("* {dir}\n")).unwrap();
        file
    }).collect();
    let quoted: Vec<String> = files.iter().map(|f| format!("{:?}", f.to_str().unwrap())).collect();
    // The visited buffers' names, and `file-name-history''s head.
    let (a, b) = (&quoted[0], &quoted[1]);
    let report = format!("(list (buffer-name (get-file-buffer {a})) (buffer-name (get-file-buffer {b}))
      (equal (mapcar (quote expand-file-name) (list (car file-name-history) (cadr file-name-history))) (list {b} {a})))");
    let expected = r#"("notes.org<a>" "notes.org<b>" t)"#;
    let mine = on_evaluator(move || {
        let mut vm = Vm::new();
        vm.set_frame_geometry(1200, 800, 20, 10).unwrap();
        home::private_home(&mut vm, "file-args");
        let mut started = startup::initialize_loadup(&mut vm, None).unwrap();
        started.files = files;
        startup::finish_loadup(&mut vm, &started).unwrap();
        vm.eval_source(&report).unwrap().display().unwrap()
    });
    assert_eq!(mine, expected);
}
