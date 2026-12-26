//! startup.el normal-top-level's locale step replayed in a restored world:
//! `set-locale-environment` from the process's LANG sets the language
//! environment and the keyboard, terminal, locale and process coding systems
//! that `char-displayable-p` and process decoding read.
#[path = "../../romacs-vm/tests/support/fast_tempdir.rs"]
mod fast_tempdir;
use fast_tempdir::fast_tempdir;
use std::process::Command;

const STATE: &str = "(princ (list (terminal-coding-system) (keyboard-coding-system) locale-coding-system
  current-language-environment current-locale-environment current-iso639-language
  default-process-coding-system (default-value 'buffer-file-coding-system)
  default-terminal-coding-system default-keyboard-coding-system keyboard-coding-system
  default-sendmail-coding-system default-file-name-coding-system default-input-method
  system-messages-locale system-time-locale
  (coding-system-priority-list) coding-category-list (mapcar #'symbol-value coding-category-list)
  (char-width #x2500) (char-width #x3bb)
  (and (char-displayable-p #x2026) t) (and (char-displayable-p #x3bb) t)
  (progn (set-terminal-coding-system nil nil t) (terminal-coding-system))))";

/// What FORM prints in a source boot under LANG: the test replays the
/// restore itself.
fn printed(lang: Option<&str>, form: &str) -> String {
    let temp = fast_tempdir("locale-replay-");
    let home = temp.path().to_path_buf();
    let mut command = Command::new(env!("CARGO_BIN_EXE_romacs-vm-gui"));
    command.args(["-Q", "--batch", "--eval", form]).current_dir(&home).env("HOME", &home)
        .env_remove("LC_ALL").env_remove("LC_CTYPE").env_remove("LANG").env("ROMACS_WORLD", "off");
    if let Some(lang) = lang { command.env("LANG", lang); }
    let output = command.output().unwrap();
    assert!(output.status.success(), "LANG={lang:?}: {}", String::from_utf8_lossy(&output.stderr));
    String::from_utf8(output.stdout).unwrap()
}

/// A VM restored from a world takes the locale step again in its own
/// process (`romacs-world-restart'), from the state the chain had before
/// its first locale step: one built under en_US.UTF-8 or ja_JP.UTF-8 and
/// restored with LANG unset, C or C.UTF-8 answers as a Romacs started under
/// that LANG, in every variable the step sets, and so does a later
/// `set-terminal-coding-system' with no coding system.
#[test]
fn a_replayed_locale_step_matches_a_fresh_start_there() {
    let fresh = [None, Some("C"), Some("C.UTF-8")].map(|lang| (lang, printed(lang, STATE)));
    let [(_, unset), (_, c), (_, utf8)] = &fresh;
    assert!(unset != c && c != utf8 && utf8 != unset, "two of these start alike: a replay that did nothing could pass");
    for built in ["en_US.UTF-8", "ja_JP.UTF-8"] {
        for (lang, expected) in &fresh {
            let setenv = lang.map_or("(setenv \"LANG\")".to_owned(), |lang| format!("(setenv \"LANG\" {lang:?})"));
            let replayed = printed(Some(built), &format!("(progn {setenv} (romacs-world-restart) {STATE})"));
            assert_eq!(&replayed, expected, "built under {built}, replayed with LANG={lang:?}");
        }
    }
}
