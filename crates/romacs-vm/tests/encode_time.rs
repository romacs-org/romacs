//! timefns.c `encode-time' against pinned GNU: decoded-time round trips,
//! date arithmetic, DST gaps and overlaps with each DST hint, fixed, POSIX
//! and TZif zones, fractional seconds, the obsolescent argument convention
//! and the errors; zones glibc cannot use are UTC. Where glibc's answer
//! hangs on its own state, the time an ambiguous local time picks or the
//! `posixrules' file a rule-less TZ borrows, the documented contract is
//! tested instead.
use romacs_vm::Vm;
include!("support/eval.rs");

/// An ambiguous local time with no DST hint is one of its two instants
/// (timefns.c: mktime decides), whichever times were encoded before it:
/// true on pinned GNU and here.
#[test]
fn an_ambiguous_time_is_either_of_its_instants() {
    let source = r#"(let ((athens '(1729989000 1729992600)) (paris '(1729989000 1729992600)))
  (and (memq (encode-time '(0 30 3 27 10 2024 nil -1 "Europe/Athens")) athens)
       (progn (encode-time '(0 30 3 27 10 2024 nil t "Europe/Athens")) (memq (encode-time '(0 30 3 27 10 2024 nil -1 "Europe/Athens")) athens))
       (progn (encode-time '(0 30 3 27 10 2024 nil nil "Europe/Athens")) (memq (encode-time '(0 30 3 27 10 2024 nil -1 "Europe/Athens")) athens))
       (progn (set-time-zone-rule "Europe/Paris") (encode-time '(0 30 2 27 10 2024 nil t nil)) (set-time-zone-rule t) (encode-time '(0 0 0 1 7 2024 nil nil nil))
              (set-time-zone-rule "Europe/Paris") (memq (encode-time '(0 30 2 27 10 2024 nil -1 nil)) paris))
       t))"#;
    let binary = std::env::var("ROMACS_GNU_ORACLE").expect("pinned GNU oracle");
    let output = std::process::Command::new(&binary).args(["-Q", "--batch", "--eval", &format!("(prin1 {source})")]).output().unwrap();
    assert_eq!(String::from_utf8_lossy(&output.stdout), "t", "{}", String::from_utf8_lossy(&output.stderr));
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    assert_eq!(vm.eval_source(source).unwrap().display().unwrap(), "t");
}

/// A TZ that names a DST zone but gives no rule changes as the United
/// States has since 2007 (POSIX leaves the rule to the implementation;
/// glibc borrows the `posixrules` file's).
#[test]
fn a_rule_less_tz_follows_the_us_rule() {
    let source = r#"(let ((ok t))
  (dolist (zone '("FOO3BAR" "FOO5BAR" "FOO3BAR4" "FOO5BAR4"))
    (let ((ruled (concat zone ",M3.2.0,M11.1.0")))
      (dolist (time '(953571600 1710054000 1710061200 1719835200 1730602800 1730606400 1730613600 2224771200))
        (unless (equal (current-time-zone time zone) (current-time-zone time ruled)) (setq ok (list zone time))))
      (dolist (local '((0 0 12 20 3 2000) (0 0 12 1 7 2024) (0 30 2 10 3 2024) (0 0 4 3 11 2024) (0 0 12 1 7 2040)))
        (unless (equal (encode-time (append local (list nil -1 zone))) (encode-time (append local (list nil -1 ruled))))
          (setq ok (list zone local))))))
  ok)"#;
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    assert_eq!(vm.eval_source(source).unwrap().display().unwrap(), "t");
}
