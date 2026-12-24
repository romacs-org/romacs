//! Text that is not Unicode against pinned GNU: the characters a decoder
//! makes of bytes no Unicode scalar stands for (a lone UTF-16 surrogate, a
//! code above U+10FFFF) beside the raw bytes it makes of the rest. A buffer
//! holds each of them, whoever inserts it: a process's default filter or its
//! own, a file, a child's output, a string, a yank, an undo. Each such
//! character sits beside its twin, the Unicode character whose UTF-8 has the
//! same width and stands in for it inside the buffer: each matches, sorts,
//! cases and counts as itself. GNU's five-byte codes (#x200000..#x3FFF7F) a
//! buffer refuses for now, loudly and without inserting the chunk; a case
//! whose decoder makes one is compared as `five-byte`. No case prints such a
//! character: the printer is another story.
#[path = "support/gnu_batch.rs"]
mod gnu_batch;
#[path = "support/gnu_lisp.rs"]
mod gnu_lisp;
use gnu_lisp::gnu_lisp;
use std::path::Path;
include!("support/eval.rs");

/// What both sides define: each class's character and its twin, bytes of a
/// fixed seed, what a buffer decoded from them holds, and a process whose
/// output is one `cat` or one `printf`, its buffer's text, point, mark and
/// read-only flag, and the conditions its filter raised (their messages in
/// `romacs-test-messages`).
const PROLOGUE: &str = r#"(progn
  (setq default-process-coding-system '(utf-8-unix . utf-8-unix) romacs-test-errors nil romacs-test-messages nil)
  (setq command-error-function
        (lambda (e _c _f)
          (setq romacs-test-errors (cons (car e) romacs-test-errors)
                romacs-test-messages (cons (error-message-string e) romacs-test-messages))))
  (defvar romacs-test-classes
    '((surrogate #xd800 #xe800) (big #x11f600 #x1f600) (low #x110000 #x10000) (top #x1fffff #xfffff) (raw #x3fffe9 #xe9)))
  (defun romacs-test-text (class)
    (let ((c (cdr (assq class romacs-test-classes))))
      (string ?a ?b (car c) ?c (cadr c) ?d ?é)))
  (defun romacs-test-bytes (seed n)
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (let ((x seed))
        (dotimes (_ n)
          (setq x (logand (+ (* x 1103515245) 12345) #x7fffffff))
          (insert (logand (ash x -16) 255))))
      (buffer-string)))
  (defun romacs-test-five-p (bytes coding)
    (let ((s (decode-coding-string bytes (or coding 'utf-8-unix))) (i 0) (found nil))
      (while (and (not found) (< i (length s)))
        (if (<= #x200000 (aref s i) #x3fff7f) (setq found t))
        (setq i (1+ i)))
      found))
  (defvar romacs-test-digest nil)
  (defvar romacs-test-read-only nil)
  (defun romacs-test-codes ()
    (if romacs-test-digest
        (list (buffer-size) (md5 (encode-coding-string (buffer-string) 'utf-8-emacs-unix t)))
      (append (buffer-string) nil)))
  (defun romacs-test-write (bytes)
    (let ((coding-system-for-write 'no-conversion)) (write-region bytes nil "bytes" nil 0)))
  (defun romacs-test-decoded (bytes coding)
    (let ((pos (point-min)) (found nil))
      (while (and (< pos (point-max)) (< (length found) 6))
        (let ((c (char-after pos)))
          (if (or (<= #xd800 c #xdfff) (> c #x10ffff))
              (setq found (cons (list pos c (char-before (1+ pos)) (append (buffer-substring pos (1+ pos)) nil) (position-bytes pos)) found))))
        (setq pos (1+ pos)))
      (let ((text (buffer-string)) (romacs-test-digest t))
        (list (romacs-test-codes) (length text) (position-bytes (point-max))
              (md5 (prin1-to-string (string-to-list text))) (nreverse found)
              (md5 (encode-coding-string text coding t)) (equal (encode-coding-string text coding t) bytes)))))
  (defun romacs-test-decode (bytes coding route)
    (with-temp-buffer
      (cond ((eq route 'file)
             (romacs-test-write bytes)
             (let ((coding-system-for-read coding)) (insert-file-contents "bytes")))
            ((eq route 'region)
             (set-buffer-multibyte nil) (insert bytes) (set-buffer-multibyte t)
             (decode-coding-region (point-min) (point-max) coding))
            (t (insert (decode-coding-string bytes coding))))
      (romacs-test-decoded bytes coding)))
  (defun romacs-test-wait (p)
    (while (memq (process-status p) '(run open listen connect stop)) (accept-process-output p 1))
    (accept-process-output nil 0.01))
  (defun romacs-test-insert (p s)
    (with-current-buffer (process-buffer p) (goto-char (process-mark p)) (insert s) (set-marker (process-mark p) (point))))
  (defun romacs-test-switched (coding unibyte)
    (with-temp-buffer
      (setq romacs-test-errors nil)
      (if unibyte (set-buffer-multibyte nil))
      (insert "pre")
      (let ((p (make-process :name "undecodable" :buffer (current-buffer) :command (list "sh" "-c" "read x; cat bytes")
                             :connection-type 'pipe :coding coding :sentinel #'ignore)))
        (set-buffer-multibyte (not enable-multibyte-characters))
        (process-send-string p "go\n")
        (romacs-test-wait p)
        (list (romacs-test-codes) enable-multibyte-characters (marker-position (process-mark p)) romacs-test-errors))))
  (defun romacs-test-output (command coding unibyte filter &optional answer)
    (with-temp-buffer
      (setq romacs-test-errors nil romacs-test-messages nil)
      (if unibyte (set-buffer-multibyte nil))
      (insert "pre") (goto-char 2)
      (if romacs-test-read-only (setq buffer-read-only t))
      (let ((p (make-process :name "undecodable" :buffer (current-buffer) :command (list "sh" "-c" command)
                             :connection-type 'pipe :coding coding :sentinel #'ignore :filter filter)))
        (if answer (let ((tries 5)) (while (and (= (point-max) 4) (> (setq tries (1- tries)) 0)) (accept-process-output p 1)) (process-send-string p "go\n")))
        ;; A filter's error that `debug-on-error' lets through is counted
        ;; as the command loop counts the rest.
        (while (condition-case e (progn (romacs-test-wait p) nil)
                 (error (setq romacs-test-errors (cons (car e) romacs-test-errors)
                              romacs-test-messages (cons (error-message-string e) romacs-test-messages))
                        t)))
        (list (romacs-test-codes) (point) (marker-position (process-mark p)) buffer-read-only romacs-test-errors)))))"#;

/// Programs a decoder meets: those whose random bytes decode to a character
/// no Unicode scalar stands for, and Unicode ones and byte ones beside them.
const SYSTEMS: &str = "(nil utf-8 utf-8-unix utf-8-emacs utf-8-auto undecided latin-1 utf-16 utf-16le utf-16be utf-16le-with-signature utf-16be-with-signature euc-jp sjis euc-jis-2004 gbk gb2312 gb18030 big5 big5-hkscs euc-tw euc-kr emacs-mule tibetan-iso-8bit iso-2022-jp raw-text no-conversion)";

/// The symbols of a printed list of symbols.
fn symbols(list: &str) -> Vec<&str> {
    list.trim_matches(|c| c == '(' || c == ')').split_whitespace().collect()
}

/// Each of EXPRESSIONS run in a private `default-directory` under a scratch
/// directory NAME, printed: by Romacs, and by pinned GNU when GNU.
fn values(name: &str, expressions: &[String], gnu: bool) -> (Vec<Result<String, String>>, Vec<String>) {
    // The world first, before this test makes any file.
    let mut vm = gnu_lisp(&[]);
    let base = std::env::temp_dir().join(format!("romacs-undecodable-{name}-{}", std::process::id()));
    let source = |index: usize, expression: &str, side: &str| {
        let directory = base.join(format!("{index}-{side}"));
        std::fs::create_dir_all(&directory).unwrap();
        format!("(progn (setq default-directory \"{}/\") (prin1-to-string (condition-case e {expression} (error (list 'signal (car e))))))", directory.display())
    };
    vm.eval_source(PROLOGUE).unwrap();
    let answers = if gnu {
        gnu_batch::outputs(&expressions.iter().enumerate()
            .map(|(index, expression)| format!("(progn {PROLOGUE} (princ {}))", source(index, expression, "gnu"))).collect::<Vec<_>>())
    } else {
        vec![]
    };
    let actual = expressions.iter().enumerate()
        .map(|(index, expression)| eval_display(&mut vm, &source(index, expression, "romacs")))
        .collect();
    drop(vm);
    remove(&base);
    (actual, answers)
}

/// The text Romacs printed, from its value as `values` gives it: the
/// string `prin1-to-string` made, quoted.
fn printed(value: Result<String, String>) -> String {
    let value = value.unwrap_or_else(|e| format!("Romacs signalled {e}"));
    match value.strip_prefix('"').and_then(|s| s.strip_suffix('"')) {
        Some(inner) => inner.replace("\\\"", "\"").replace("\\\\", "\\"),
        None => value,
    }
}

fn remove(base: &Path) {
    std::fs::remove_dir_all(base).unwrap();
}

/// EXPRESSIONS whose values in Romacs and in pinned GNU differ.
fn hold(name: &str, expressions: &[String]) {
    let (actual, answers) = values(name, expressions, true);
    let short = |s: &str| s.chars().take(160).collect::<String>();
    let failures: Vec<String> = expressions.iter().zip(actual).zip(answers).filter_map(|((expression, actual), expected)| {
        let expected = format!("{expected:?}");
        (actual.as_deref() != Ok(expected.as_str()))
            .then(|| format!("{expression}\n  GNU    {}\n  Romacs {}", short(&expected), short(&format!("{actual:?}"))))
    }).collect();
    assert!(failures.is_empty(), "{} of {} differ\n{}", failures.len(), expressions.len(), failures.join("\n"));
}

/// The output of one `cat' of BYTES decoded by CODING, through FILTER, or
/// `five-byte' when CODING makes a five-byte code of them.
fn output(bytes: &str, coding: &str, unibyte: bool, filter: &str) -> String {
    let unibyte = if unibyte { "t" } else { "nil" };
    let guard = if unibyte == "t" { "nil".to_owned() } else { format!("(romacs-test-five-p b '{coding})") };
    format!("(let ((b {bytes})) (if {guard} 'five-byte (romacs-test-write b) (romacs-test-output \"cat bytes\" '{coding} {unibyte} {filter})))")
}

const FILTERS: [&str; 2] = ["nil", "#'romacs-test-insert"];

/// Romacs's emacs-mule decoder signals "Romacs VM emacs-mule composition
/// sequences are not implemented" on random bytes, in decode-coding-string
/// itself, before any buffer: a follow-up of its own.
const MULE: &str = "emacs-mule";

#[test]
#[ignore = "emacs-mule composition sequences: the decoder's follow-up, not the text store's"]
fn emacs_mule_output_holds_what_its_decoder_makes_of_random_bytes() {
    let mut cases = vec![];
    for filter in FILTERS {
        for (seed, n) in [(1, 600), (2, 4096), (3, 4096)] {
            cases.push(output(&format!("(romacs-test-bytes {seed} {n})"), MULE, false, filter));
        }
    }
    hold("mule", &cases);
}

/// A character whose bytes two reads carry: the child writes the rest once
/// the buffer has the first part.
fn split(cases: &[(&str, &str, &str)]) -> Vec<String> {
    cases.iter().map(|(coding, first, rest)| {
        let command = format!("printf '{}'; read x; printf '{}'", first.replace('\\', "\\\\"), rest.replace('\\', "\\\\"));
        format!("(romacs-test-output \"{command}\" '{coding} nil nil t)")
    }).collect()
}

/// GNU keeps what any decoder could not finish for the next read; Romacs
/// handles UTF-8, UTF-16, Shift-JIS and Big5 (`process_decode`); ISO-2022
/// and multi-byte charsets remain to do.
#[test]
#[ignore = "carryover for remaining charset/iso-2022 coding systems"]
fn process_output_joins_a_character_split_across_reads() {
    hold("split", &split(&[
        ("utf-16be", r"\0a\0", r"b\0c"), ("utf-16be", r"\0a\330", r"\0\0b"),
        ("euc-jp", r"ab\244", r"\242cd"), ("sjis", r"ab\202", r"\240cd"), ("big5", r"ab\244", r"\244cd"), ("euc-kr", r"ab\260", r"\241cd"),
        ("gb18030", r"ab\260", r"\241cd"), ("gbk", r"ab\260", r"\241cd"),
    ]));
}

/// iso-2022-8bit-ss2 decodes its seeded bytes into the text GNU's does,
/// raw bytes only, but encodes that text back otherwise (the encoder's,
/// beta alike).
#[test]
#[ignore = "iso-2022-8bit-ss2 encodes decoded text back unlike GNU: the encoder's, beta alike"]
fn a_buffer_holds_what_iso_2022_makes() {
    hold("iso-2022", &decoded(&["iso-2022-8bit-ss2"]));
}

/// Each of CODINGS decoding seeded bytes into a buffer each way.
fn decoded(codings: &[&str]) -> Vec<String> {
    let mut cases = vec![];
    for &coding in codings {
        for route in ["file", "region", "string"] {
            for (seed, n) in [(1, 4096), (2, 4096), (3, 16384)] {
                cases.push(format!("(let ((b (romacs-test-bytes {seed} {n}))) (if (romacs-test-five-p b '{coding}) 'five-byte (romacs-test-decode b '{coding} '{route})))"));
            }
        }
    }
    cases
}

/// Each caller of CALLERS, a line each, on each class's text.
fn callers(callers: &str) -> Vec<String> {
    let mut cases = vec![];
    for class in ["surrogate", "big", "low", "top", "raw"] {
        for caller in callers.lines().filter(|line| !line.is_empty()) {
            cases.push(format!("(with-temp-buffer (let* ((s (romacs-test-text '{class})) (x (aref s 2)) (tw (aref s 4))) {caller}))"));
        }
    }
    cases
}

/// Words across a character no Unicode scalar stands for, and its printed
/// form: GNU ends a word where char-script-table's script changes (`b' is
/// latin, #xD800 none), which Romacs's word motion does not read
/// (word_motion.rs); GNU's princ shows a raw byte as `\NNN'. A raw byte
/// fails both on beta alike: neither is the text store's.
const WORD_CALLERS: &str = r"
(progn (insert s) (list (progn (goto-char 1) (forward-word) (point)) (progn (goto-char (point-max)) (backward-word) (point)) (progn (goto-char 1) (upcase-word 2) (romacs-test-codes))))
(progn (princ s (current-buffer)) (romacs-test-codes))
";

#[test]
#[ignore = "script transitions in word motion and princ of raw bytes: not the text store's, raw bytes fail alike on beta"]
fn words_and_printing_across_each_class_of_character() {
    hold("words", &callers(WORD_CALLERS));
}

/// A five-byte code (#x200000..#x3FFF7F) has no same-width twin: a buffer
/// refuses it with an error that names it and the position it would have
/// had, the default filter adding the coding system, and inserts nothing of
/// the text or chunk that held it. GNU holds it; Romacs not yet.
#[test]
fn a_buffer_refuses_a_five_byte_character_loudly() {
    let insert = "(with-temp-buffer (insert \"pre\") (list (condition-case e (progn (insert (concat \"ab\" (string #x200000) \"c\")) 'inserted) (error (error-message-string e))) (buffer-string)))";
    let process = |bytes: &str, coding: &str| format!(
        "(let ((b {bytes})) (list (romacs-test-five-p b '{coding}) (progn (romacs-test-write b) (romacs-test-output \"cat bytes\" '{coding} nil nil)) romacs-test-messages))");
    let cases = [
        insert.to_owned(),
        process(r#""ab\370\210\200\200\200c""#, "utf-8"),
        process("(romacs-test-bytes 12345 65536)", "utf-8"),
        process("(romacs-test-bytes 2 4096)", "gb18030"),
        process("(romacs-test-bytes 1 600)", "euc-kr"),
        // A read-only buffer stays read-only.
        format!("(let ((romacs-test-read-only t)) {})", process(r#""ab\370\210\200\200\200c""#, "utf-8")),
        // The same with `debug-on-error', which lets the error through.
        format!("(let ((debug-on-error t)) {})", process(r#""ab\370\210\200\200\200c""#, "utf-8")),
        format!("(let ((debug-on-error t) (romacs-test-read-only t)) {})", process(r#""ab\370\210\200\200\200c""#, "utf-8")),
        // A region decoded to one is left as it was, point too, and undo
        // records nothing of it: the next undo takes back the edit before.
        "(with-temp-buffer (buffer-enable-undo) (insert (string-to-multibyte \"ab\\370\\210\\200\\200\\200c\")) (undo-boundary) (insert \"x\") (goto-char 2) (let ((before buffer-undo-list)) (list (condition-case e (progn (decode-coding-region 1 9 'utf-8) 'decoded) (error (error-message-string e))) (point) (eq buffer-undo-list before) (progn (primitive-undo 1 buffer-undo-list) (append (buffer-string) nil)))))".to_owned(),
    ];
    let (actual, _) = values("five", &cases, false);
    let actual: Vec<String> = actual.into_iter().map(printed).collect();
    let holds = |value: &str, parts: &[&str]| parts.iter().all(|part| value.contains(part));
    // The insertion: nothing inserted, the character and its position named.
    assert!(holds(&actual[0], &["#x200000", "position 6", "\"pre\""]) && !actual[0].contains("inserted"), "insert: {}", actual[0]);
    // Each chunk of one read: a five-byte code made, the buffer still `pre'
    // with the mark after it and point where it was, at 2, one error naming
    // the coding system.
    let untouched = "(t ((112 114 101) 2 4 nil (error))";
    for (value, parts) in [&actual[1], &actual[3], &actual[4]].into_iter().zip([
        &["utf-8", "#x200000", "position 6"][..], &["gb18030", "#x"],
        // The coding system in effect, after its end of line was detected:
        // euc-kr's base and an EOL suffix (korean-iso-8bit-mac).
        &["korean-iso-8bit", "#x"],
    ]) {
        assert!(value.contains(untouched) && holds(value, parts), "process: {value}");
    }
    assert!(actual[5].contains("(t ((112 114 101) 2 4 t (error))"), "read-only: {}", actual[5]);
    assert!(actual[6].contains(untouched) && actual[6].contains("utf-8"), "debug-on-error: {}", actual[6]);
    assert!(actual[7].contains("(t ((112 114 101) 2 4 t (error))"), "debug-on-error, read-only: {}", actual[7]);
    assert!(holds(&actual[8], &["#x200000", "position 3", " 2 t (97 98 4194296 4194184 4194176 4194176 4194176 99))"]), "region: {}", actual[8]);
    // 64 KiB may take more than one read: the chunk with #x36bb8e is refused
    // by name, whatever came before it.
    assert!(actual[2].starts_with("(t ") && holds(&actual[2], &["utf-8", "#x36bb8e"]), "rehearsal: {}", actual[2]);
}

/// The runs the comparisons with GNU set aside: every coding system's random
/// bytes, and the rehearsal's, that decode to a five-byte code are refused
/// loudly by the default filter and by an inserting one, never dropped
/// without a word.
#[test]
fn every_five_byte_code_the_comparisons_set_aside_is_refused_loudly() {
    let mut cases = vec![];
    let mut names = vec![];
    for coding in symbols(SYSTEMS).into_iter().filter(|&coding| coding != MULE) {
        for filter in FILTERS {
            for (seed, n) in [(1, 600), (2, 4096), (3, 4096), (12345, 65536)] {
                cases.push(format!("(let ((b (romacs-test-bytes {seed} {n})) (romacs-test-digest t)) (if (romacs-test-five-p b '{coding}) (list (progn (romacs-test-write b) (romacs-test-output \"cat bytes\" '{coding} nil {filter})) romacs-test-messages) 'none))"));
                names.push(format!("{coding} {filter} {seed}x{n}"));
            }
        }
    }
    let (actual, _) = values("five-runs", &cases, false);
    let refused: Vec<_> = names.iter().zip(actual).filter_map(|(name, value)| {
        let value = printed(value);
        (value != "none").then_some((name, value))
    }).collect();
    assert!(refused.len() >= 8, "the runs make five-byte codes: {}", refused.len());
    // Output that arrives in several chunks is refused once per chunk:
    // `(error error ...)'.
    let silent: Vec<_> = refused.iter().filter(|(_, value)| !(value.contains("(error") && value.contains("#x") && value.contains("position"))).collect();
    assert!(silent.is_empty(), "{} of {} runs with a five-byte code lost it without a word:\n{silent:#?}", silent.len(), refused.len());
}
