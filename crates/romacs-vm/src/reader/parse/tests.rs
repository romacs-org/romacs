use super::*;
use crate::{Value, data::Object};
include!("oracle_tests.rs");

#[test]
fn source_strings_lower_by_content() -> crate::Result<()> {
    let mut vm = Vm::new();
    let ascii = vm.byte_string(b"ab");
    assert!(matches!(vm.source_form(ascii, 0)?, crate::Form::Bytes(b) if b == b"ab"));
    let text = vm.make_lisp_string("é".as_bytes().to_vec(), true);
    assert!(matches!(vm.source_form(text, 0)?, crate::Form::String(s) if s == "é"));
    Ok(())
}

#[test]
fn reader_string_basic() {
    let mut vm = Vm::new();
    let value = vm
        .eval_source_raw(r#"(read "(a 17 . b) trailing")"#)
        .unwrap();
    assert_eq!(vm.display(value).unwrap(), "(a 17 . b)");
}

#[test]
fn partial_reader_forms_survive_compaction_between_subforms() {
    let mut vm = Vm::new();
    let shown = crate::threaded::toplevel(&mut vm, (), |mut m, gc, ()| {
        let source = r#"("first" ["second" ("third")] '"fourth" . "tail")"#;
        let input = Input::Host { text: source.as_bytes(), byte: 0 };
        let (mut reader, mark) = Reader::begin(&mut m, Some(gc), input, None);
        reader.collect_subforms = true;
        let root = reader.form(0);
        m.leaf((root, mark), |vm, (root, mark)| {
            let shown = root.and_then(|root| vm.display(vm.mutator.external_roots[root]));
            vm.mutator.external_roots.truncate(mark);
            shown
        })
    });
    assert_eq!(
        shown,
        Ok(r#"("first" ["second" ("third")] (quote "fourth") . "tail")"#.to_owned()),
        "partial reader forms must be forwarded"
    );
}

/// SOURCE's value, printed, or the VM's error.
fn evaluated(vm: &mut Vm, source: &str) -> String {
    match vm.eval_source_raw(source) {
        Ok(value) => vm.display(value).unwrap(),
        Err(e) => format!("VM-ERROR {e}"),
    }
}

#[test]
fn property_ranges_use_character_offsets_and_check_types_before_bounds() {
    let mut vm = Vm::new();
    let source = r##"(let ((s (read "#(\"αβγ\" 2 1 (face bold))")))
        (list (text-properties-at 0 s) (text-properties-at 1 s) (text-properties-at 2 s)
              (condition-case e (read "#(\"a\" -1 bad nil)") (error e))
              (condition-case e (read "#(\"a\" 4294967296 0 nil)") (error e))))"##;
    assert_eq!(evaluated(&mut vm, source),
        "(nil (face bold) nil (wrong-type-argument integer-or-marker-p bad) (args-out-of-range 4294967296 0))");
}

#[test]
fn character_modifiers_keep_raw_bytes_distinct_from_unicode() {
    let mut vm = Vm::new();
    let source = r#"(let ((raw "\M-a\377\C- \S-z") (mixed "\M-a\u00E1"))
        (list (multibyte-string-p raw) (aref raw 0) (aref raw 1) (aref raw 2) (aref raw 3)
              (multibyte-string-p mixed) (aref mixed 0) (aref mixed 1)))"#;
    assert_eq!(evaluated(&mut vm, source), "(nil 225 255 0 90 t 4194273 225)");
}

#[test]
fn a_streams_throw_crosses_read() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude_raw().unwrap();
    assert_eq!(evaluated(&mut vm, "(catch 'out (read (lambda (&optional _) (throw 'out 'thrown))))"), "thrown");
}

/// A stream's signal reaches `read`'s caller as the stream raised it: a
/// handler runs once for it, not again for a signal the reader re-raised.
#[test]
fn a_streams_signal_reaches_its_handler_once() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude_raw().unwrap();
    let ran = evaluated(&mut vm, r#"(let ((ran 0))
        (list (condition-case e
                  (handler-bind-1 (lambda () (read (lambda (&optional _) (error "stream"))))
                                  '(error) (lambda (_) (setq ran (1+ ran))))
                (error e))
              ran))"#);
    assert_eq!(ran, r#"((error "stream") 1)"#);
}

/// A function stream whose every call (each `get` and `unget`) collects
/// and moves every live object (GC stress 1, through the production
/// `read`), under a shared `#1=` list, a property string and a dotted
/// list: what the reader has read so far stays whole.
#[test]
fn partial_forms_survive_a_stream_that_collects() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude_raw().unwrap();
    let before = vm.heap_stats().collections;
    vm.set_gc_stress(1);
    let shown = evaluated(&mut vm, r#"(let* ((s "(#1=(a \"x\") #1# #(\"pro\" 0 1 (face bold)) (b . c))") (i 0)
             (v (read (lambda (&optional c)
                        (if c (setq i (1- i))
                          (if (< i (length s)) (prog1 (aref s i) (setq i (1+ i))) nil))))))
        (list (eq (nth 0 v) (nth 1 v)) (nth 0 v) (get-text-property 0 'face (nth 2 v)) (nth 3 v)))"#);
    vm.set_gc_stress(0);
    assert!(vm.heap_stats().collections > before + 40, "a collection at every stream call");
    assert_eq!(shown, r#"(t (a "x") bold (b . c))"#);
}

/// `char-from-name`, called for a `\N{NAME}` by name, may collect, signal
/// or throw, as a stream may.
#[test]
fn char_from_name_may_collect_signal_or_throw() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude_raw().unwrap();
    evaluated(&mut vm, r#"(defun char-from-name (name &optional _) (and (equal name "BULLET") 8226))"#);
    vm.set_gc_stress(1);
    let read = evaluated(&mut vm, r#"(read "(\"keep\" ?\\N{BULLET} [x])")"#);
    vm.set_gc_stress(0);
    assert_eq!(read, r#"("keep" 8226 [x])"#);
    evaluated(&mut vm, r#"(defun char-from-name (&rest _) (error "named"))"#);
    assert_eq!(evaluated(&mut vm, r#"(condition-case e (read "?\\N{BULLET}") (error (car (cdr e))))"#), r#""named""#);
    evaluated(&mut vm, r"(defun char-from-name (&rest _) (throw 'name 'thrown))");
    assert_eq!(evaluated(&mut vm, r#"(catch 'name (read "?\\N{BULLET}"))"#), "thrown");
}

#[test]
fn a_long_list_read_quits_between_elements() {
    check_interrupt(&format!("({})", (0..5000).map(|i| i.to_string()).collect::<Vec<_>>().join(" ")));
}

#[test]
fn a_long_record_read_quits_between_fields() {
    check_interrupt(&format!("#s(tag{})", " nil".repeat(2048)));
}

fn busy_reader() -> (Vm, std::sync::Arc<crate::quit::QuitSignal>) {
    let mut vm = Vm::new();
    vm.install_lisp_prelude_raw().unwrap();
    let signal = std::sync::Arc::new(crate::quit::QuitSignal::new());
    vm.share_quit_signal(signal.clone());
    vm.enter_busy();
    (vm, signal)
}

/// Call the reader past the engine's entry poll. Only the reader can
/// take this press. Under inhibit-quit the press stays pending.
fn check_interrupt(text: &str) {
    let (mut vm, signal) = busy_reader();
    // 0: read whole; 1: quit; 2: another failure.
    let read = |vm: &mut Vm| -> u8 {
        let string = vm.make_lisp_string(text.as_bytes().to_vec(), false);
        let end = vm.str_view(string).unwrap().len();
        vm.mutator.external_roots.push(string);
        let root = vm.mutator.external_roots.len() - 1;
        let outcome = crate::threaded::toplevel(vm, (root, end), |mut m, gc, (root, end)| {
            super::super::read_string(&mut m, Some(gc), (root, 0, end), (), |vm, (), read| match read {
                Ok(Some(_)) => 0,
                Err((_, Some((condition, _)))) if condition == vm.intern("quit") => 1,
                _ => 2,
            })
        });
        vm.mutator.external_roots.truncate(root);
        outcome
    };
    assert!(signal.interrupt(), "a busy evaluator takes the press");
    assert_eq!(read(&mut vm), 1, "the read did not quit");
    vm.mutator.quit_ends();
    vm.mutator.propagated_escape = None;
    vm.eval_source_raw("(setq inhibit-quit t)").unwrap();
    assert!(signal.interrupt(), "a busy evaluator takes the press");
    assert_eq!(read(&mut vm), 0, "under inhibit-quit the read ends");
    assert!(signal.due(), "inhibit-quit holds the press");
}

/// A read without the permission (`Vm::read_string_unlent`) calls no
/// Lisp: it refuses a `\N{NAME}` by name, and still reads `\N{U+XXXX}`.
#[test]
fn a_read_without_the_permission_calls_no_lisp() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude_raw().unwrap();
    evaluated(&mut vm, r#"(defun char-from-name (&rest _) (error "called"))"#);
    for (text, read) in [(r"?\N{BULLET}", "refused"), (r"?\N{U+2022}", "8226")] {
        let string = vm.make_lisp_string(text.as_bytes().to_vec(), true);
        let end = vm.str_view(string).unwrap().len();
        let got = match vm.read_string_unlent(string, 0, end) {
            Ok(Some((value, ..))) => vm.display(value).unwrap(),
            Ok(None) => "nothing".into(),
            Err((message, _)) if message.contains("calls no Lisp") => "refused".into(),
            Err((message, _)) => message,
        };
        assert_eq!(got, read, "{text}");
    }
}

/// Every Lisp half a leaf primitive installs (`lisp/vm/`) reads without
/// the permission, as its primitive reads it at its first call: no
/// `\N{NAME}` by name in them.
#[test]
fn the_leaves_lisp_halves_read_without_lisp() {
    let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../lisp/vm");
    let mut files: Vec<_> = std::fs::read_dir(&dir).unwrap().map(|e| e.unwrap().path())
        .filter(|p| p.extension().is_some_and(|e| e == "el")).collect();
    files.sort();
    assert!(files.len() >= 10, "the halves under {}", dir.display());
    let mut vm = Vm::new();
    for file in files {
        let text = std::fs::read_to_string(&file).unwrap();
        let string = vm.make_lisp_string(text.into_bytes(), true);
        let end = vm.str_view(string).unwrap().len();
        let mut at = 0;
        let mut forms = 0;
        loop {
            match vm.read_string_unlent(string, at, end) {
                Ok(Some((_, _, read))) => { at += read; forms += 1; }
                Ok(None) => break,
                Err((message, _)) => panic!("{}: form {forms}: {message}", file.display()),
            }
        }
        assert!(forms > 0, "{}", file.display());
    }
}

/// GNU lread.c suspends symbol positioning in both of the inner forms,
/// including a vector inside a record. The enclosing list resumes it.
#[test]
fn nested_sequences_restore_symbol_positions() {
    let source = r#"(let* ((v (read-positioning-symbols "(α #s(tag b [c]) #(\"x\" 0 1 (prop value)) end)"))
                            (r (nth 1 v)) (s (nth 2 v)))
        (list (symbol-with-pos-pos (car v))
              (symbol-with-pos-p (aref r 0))
              (symbol-with-pos-p (aref r 1))
              (symbol-with-pos-p (aref (aref r 2) 0))
              (symbol-with-pos-p (get-text-property 0 'prop s))
              (symbol-with-pos-pos (nth 3 v))))"#;
    let mut vm = Vm::new();
    assert_eq!(evaluated(&mut vm, source), "(1 nil nil nil nil 41)");
}

#[test]
fn record_fields_keep_raw_bytes_and_respect_string_bounds() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude_raw().unwrap();
    let raw = r##"(let* ((s (concat (unibyte-string 255 32) "#s(tag \"" (unibyte-string 128 255) "\") remainder"))
                         (read (read-from-string s 2)) (v (aref (car read) 1)))
                   (list (multibyte-string-p v) (aref v 0) (aref v 1) (cdr read)))"##;
    assert_eq!(evaluated(&mut vm, raw), "(nil 128 255 14)");
    let cut = r#"(let ((s "αβλ #s(tag 1) tail"))
                   (list (cdr (read-from-string s 3 13))
                         (condition-case e (read-from-string s 3 12) (error e))))"#;
    assert_eq!(evaluated(&mut vm, cut), "(13 (end-of-file))");
}

#[test]
fn bad_sequence_openers_report_the_unread_character() {
    let mut vm = Vm::new();
    for prefix in ["#s", "#^", "#^^"] {
        for suffix in ["", "β"] {
            let text = format!("{prefix}{suffix}");
            let source = format!(r#"(condition-case e (read "{text}") (error e))"#);
            assert_eq!(evaluated(&mut vm, &source), format!(r#"(invalid-read-syntax "{text}")"#));
        }
    }
}

#[test]
fn skipped_hashbang_lines_do_not_nest_the_next_form() {
    let mut vm = Vm::new();
    let lines = "#!λ\n".repeat(16_384);
    let source = format!("{lines}42 tail");
    let (value, used) = vm.read_source_raw(&source).unwrap().unwrap();
    assert_eq!(value.integer_value(), Some(42));
    assert_eq!(used, lines.len() + 2);
}

/// A callback sees the consumed position, then moves the source past a
/// word the reader could already have decoded. A marker leaves point alone.
#[test]
fn named_escape_resumes_at_the_position_lisp_left() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude_raw().unwrap();
    let source = r#"(progn
        (defvar seen-before nil)
        (defvar current-marker nil)
        (defun char-from-name (&rest _)
          (if current-marker
              (progn (setq seen-before (marker-position current-marker))
                     (set-marker current-marker (+ seen-before 5)))
            (setq seen-before (point))
            (goto-char (+ seen-before 5)))
          65)
        (with-temp-buffer
          (insert "(α ?\\N{X} skip ok) tail")
          (goto-char 1)
          (let ((buffer-read (list (read (current-buffer)) seen-before (point)))
                (current-marker (copy-marker 1)))
            (goto-char (point-max))
            (list buffer-read (read current-marker) seen-before
                  (marker-position current-marker) (point)))))"#;
    assert_eq!(evaluated(&mut vm, source), "(((α 65 ok) 10 19) (α 65 ok) 10 19 24)");
}

#[test]
fn a_string_read_quits_inside_one_literal() {
    check_interrupt(&format!("\"{}\"", "a".repeat(50000)));
    check_interrupt(&format!("\"{}\"", "\\n".repeat(25000)));
}

#[test]
fn loader_quits_inside_a_host_comment() {
    let (mut vm, signal) = busy_reader();
    assert!(signal.interrupt());
    let quit = crate::threaded::toplevel(&mut vm, (), |mut m, gc, ()| {
        let source = format!(";{}\nt", "λ".repeat(RUN_POLL));
        crate::reader::read_next(&mut m, gc, source.as_bytes(), (), |_, (), result| {
            matches!(result, Err((message, at)) if message.starts_with("Quit") && (RUN_POLL..2 * RUN_POLL).contains(&at))
        })
    });
    assert!(quit && !signal.due());
}

/// Deliver the press after the closing quote, so a scan poll cannot
/// mask missing checks while converting the literal to bytes.
#[test]
fn literal_encoding_quits_after_the_closing_quote() {
    for c in ['a', 'λ'] {
        let (mut vm, signal) = busy_reader();
        let chars = vec![u32::from(c); RUN_POLL + 1];
        assert!(signal.interrupt());
        let result = build::string_literal(&mut vm, (&chars, !c.is_ascii(), true));
        assert!(matches!(result, Err((message, Some(_))) if message == "Quit"));
        assert!(!signal.due());
    }
}

#[test]
fn a_string_reads_back_its_many_properties_in_order() {
    let mut vm = Vm::new();
    let plist = (0..300).map(|i| format!("key-{i} {i}")).collect::<Vec<_>>().join(" ");
    let read = format!("(text-properties-at 0 (read {:?}))", format!("#(\"x\" 0 1 ({plist}))"));
    assert_eq!(evaluated(&mut vm, &read), format!("({plist})"));
    let circular = r##"(condition-case e (read "#(\"x\" 0 1 #1=(a 1 . #1#))") (error (car (cdr e))))"##;
    assert_eq!(evaluated(&mut vm, circular), r#""Reader cannot retain duplicate text property keys""#);
}

fn wrap_lists(vm: &mut Vm, mut v: Value, levels: usize) -> Value {
    for _ in 0..levels {
        v = vm.list_value(&[v]);
    }
    v
}

#[test]
fn spellable_handles_shared_dags_and_depth_boundaries() {
    let mut vm = Vm::new();
    let a = vm.intern("a");
    let shared = wrap_lists(&mut vm, a, 3);
    let quote = vm.intern("quote");
    // Quote datum starts at depth 1; elements of `ok_body` are at depth 2.
    // 251 levels => depth 253 + height 3 = 256 (spellable); 252 => 257 (Object).
    let ok_deep = wrap_lists(&mut vm, shared, 251);
    let ok_body = vm.list_value(&[shared, ok_deep]);
    let ok_pair = vm.list_value(&[quote, ok_body]);
    assert!(matches!(vm.source_form(ok_pair, 0).unwrap(), crate::Form::List(ref items) if matches!(items[1], crate::Form::List(_))));
    let too_deep = wrap_lists(&mut vm, shared, 252);
    let p1 = vm.list_value(&[shared, too_deep]);
    let p2 = vm.list_value(&[too_deep, shared]);
    for pair in [p1, p2] {
        let quoted = vm.list_value(&[quote, pair]);
        assert!(matches!(vm.source_form(quoted, 0).unwrap(), crate::Form::List(ref items) if matches!(items[1], crate::Form::Object(_))));
    }
    // O(V + E) memoization on 30-level shared DAGs.
    let mut cons_dag = vm.list_value(&[Value::TRUE, Value::TRUE]);
    let mut vec_dag = vm.allocate_object(Object::Vector(vec![Value::TRUE, Value::TRUE]));
    for _ in 0..30 {
        cons_dag = vm.list_value(&[cons_dag, cons_dag]);
        vec_dag = vm.allocate_object(Object::Vector(vec![vec_dag, vec_dag]));
    }
    let deep_dag = wrap_lists(&mut vm, cons_dag, 230);
    let quoted_deep = vm.list_value(&[quote, deep_dag]);
    assert!(matches!(vm.source_form(quoted_deep, 0).unwrap(), crate::Form::List(ref items) if matches!(items[1], crate::Form::Object(_))));
    let sym = vm.intern("pos-sym");
    let sympos = vm.make_symbol_with_pos(sym, Value::integer(7).unwrap());
    let dag_with_sympos = vm.allocate_object(Object::Vector(vec![vec_dag, sympos]));
    assert!(matches!(vm.eval_datum_form(dag_with_sympos).unwrap(), crate::Form::Object(_)));
    let nested_q = vm.read_source_raw(&format!("{}x", "'".repeat(200))).unwrap().unwrap().0;
    assert!(matches!(vm.source_form(nested_q, 0).unwrap(), crate::Form::List(_)));
    let nested_v = vm.read_source_raw(&format!("{}x{}", "[".repeat(200), "]".repeat(200))).unwrap().unwrap().0;
    assert!(matches!(vm.eval_datum_form(nested_v).unwrap(), crate::Form::Vector(_)));
}

#[test]
fn spellable_handles_cycles_positions_and_source_rejection() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude_raw().unwrap();
    for src in ["'#1=(a . #1#)", "'#1=[#1#]", "'#1=(a . [#1#])", "'#1=[(a . #1#)]", "'(a . #1=[#1#])"] {
        let v = vm.read_source_raw(src).unwrap().unwrap().0;
        assert!(matches!(vm.source_form(v, 0).unwrap(), crate::Form::List(ref items) if matches!(items[1], crate::Form::Object(_))), "{src}");
    }
    let cyc_vec = vm.read_source_raw("#1=[(a . #1#)]").unwrap().unwrap().0;
    assert!(matches!(vm.eval_datum_form(cyc_vec).unwrap(), crate::Form::Object(_)));
    let a = vm.intern("a");
    let quote = vm.intern("quote");
    let sym = vm.intern("pos-sym");
    let sympos = vm.make_symbol_with_pos(sym, Value::integer(7).unwrap());
    let vec_pos = vm.allocate_object(Object::Vector(vec![sympos]));
    assert!(matches!(vm.eval_datum_form(vec_pos).unwrap(), crate::Form::Object(_)));
    let dotted_cell = vm.alloc_cons(a, sympos);
    let dotted_pos = vm.allocate_object(Object::Vector(vec![dotted_cell]));
    assert!(matches!(vm.eval_datum_form(dotted_pos).unwrap(), crate::Form::Object(_)));
    // `` `',vec_pos ``: outer `(quote ...)` verifies Tree, then `,` re-enters Eval(0).
    let bq = vm.intern("`");
    let comma = vm.intern(",");
    let comma_expr = vm.list_value(&[comma, vec_pos]);
    let quote_expr = vm.list_value(&[quote, comma_expr]);
    let bq_quote_comma = vm.list_value(&[bq, quote_expr]);
    let crate::Form::List(outer) = vm.eval_datum_form(bq_quote_comma).unwrap() else { panic!("expected list") };
    let crate::Form::List(quoted_part) = &outer[1] else { panic!("expected quote") };
    let crate::Form::List(comma_part) = &quoted_part[1] else { panic!("expected comma") };
    assert!(matches!(comma_part[1], crate::Form::Object(_)));
    let closure = vm.eval_source_raw("(lambda (x) x)").unwrap();
    let closure_list = vm.list_value(&[closure]);
    let quoted_closure = vm.list_value(&[quote, closure_list]);
    assert!(vm.source_form(quoted_closure, 0).is_err());
    let vec_closure = vm.allocate_object(Object::Vector(vec![closure]));
    assert!(vm.source_form(vec_closure, 0).is_err());
    let sympos_list = vm.list_value(&[sympos]);
    let quoted_sympos = vm.list_value(&[quote, sympos_list]);
    assert!(vm.source_form(quoted_sympos, 0).is_err());
}

#[test]
fn spellable_matches_base_on_shared_spines() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude_raw().unwrap();
    assert_eq!(evaluated(&mut vm, "(let ((x '(#1=(a) . #1#))) (eq (car x) (cdr x)))"), "t");
    assert_eq!(evaluated(&mut vm, "(let ((x '(#1=[a] . #1#))) (eq (car x) (cdr x)))"), "t");
    assert_eq!(evaluated(&mut vm, "(let* ((s (list 'a)) (v (vector (cons s s))) (r (eval (list 'progn v)))) (eq r v))"), "t");
    vm.eval_source_raw("(setq r1-c (list 1 2) r1-d (cons r1-c r1-c))").unwrap();
    vm.eval_source_raw("(fset 'r1-q (cons 'macro (lambda () (list 'quote r1-d))))").unwrap();
    assert_eq!(evaluated(&mut vm, "(let ((r (r1-q))) (list (eq (car r) (cdr r)) (eq r r1-d)))"), "(t t)");
    // Indirect sharing: `inner = (list s)` is memoized before `outer = (cons inner s)`.
    let s = vm.list_value(&[Value::TRUE]);
    let inner = vm.list_value(&[s]);
    let outer = vm.alloc_cons(inner, s);
    let pair = vm.list_value(&[inner, outer]);
    let quote = vm.intern("quote");
    let quoted = vm.list_value(&[quote, pair]);
    assert!(matches!(vm.source_form(quoted, 0).unwrap(), crate::Form::List(ref items) if matches!(items[1], crate::Form::Object(_))));
    // 200-level `d = (cons d d)` is immediately unspellable via spine sharing, never O(2^200).
    let start = std::time::Instant::now();
    vm.eval_source_raw("(let ((d nil)) (dotimes (_ 200) (setq d (cons d d))) (setq r1-dd d))").unwrap();
    vm.eval_source_raw("(fset 'r1-qdd (cons 'macro (lambda () (list 'quote r1-dd))))").unwrap();
    assert_eq!(evaluated(&mut vm, "(consp (r1-qdd))"), "t");
    assert!(start.elapsed() < std::time::Duration::from_secs(2), "200-level (cons d d) hung: {:?}", start.elapsed());
}

#[test]
fn spellable_matches_base_on_dotted_vector_depths() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude_raw().unwrap();
    let a = vm.intern("a");
    let x = vm.intern("x");
    let quote = vm.intern("quote");
    let vec_x = vm.allocate_object(Object::Vector(vec![x]));
    let dotted = vm.alloc_cons(a, vec_x);
    let quoted_dotted = vm.list_value(&[quote, dotted]);
    // At starting depth 254: `dotted` is at 255 and vector element `x` is at 256 (spellable).
    assert!(matches!(vm.source_form(quoted_dotted, 254).unwrap(), crate::Form::List(ref items) if matches!(items[1], crate::Form::Dotted(..))));
    assert!(matches!(vm.expansion_form(quoted_dotted, 254).unwrap(), crate::Form::List(ref items) if matches!(items[1], crate::Form::Dotted(..))));
    // Eval vector wrapping 254 singleton lists around `(a . [x])`: outer stays Form::Vector,
    // while inner dotted `[x]` at depth 256 re-verifies to Form::Object (preserving identity).
    let wrapped = wrap_lists(&mut vm, dotted, 254);
    let eval_vec = vm.allocate_object(Object::Vector(vec![wrapped]));
    let form = vm.eval_datum_form(eval_vec).unwrap();
    let crate::Form::Vector(ref outer) = form else { panic!("expected outer Form::Vector") };
    let mut cursor = &outer[0];
    for _ in 0..254 {
        let crate::Form::List(items) = cursor else { panic!("expected wrapper list") };
        cursor = &items[0];
    }
    assert!(matches!(cursor, crate::Form::Dotted(_, tail) if matches!(tail.as_ref(), crate::Form::Object(_))));
    let eval_ident = r"(let* ((inner (vector 'x))
                              (d (cons 'a inner))
                              (i 0))
                         (while (< i 253) (setq d (list d) i (1+ i)))
                         (let* ((outer (vector d))
                                (res (eval (list 'progn outer)))
                                (cur (aref res 0))
                                (j 0))
                           (while (< j 253) (setq cur (car cur) j (1+ j)))
                           (list (not (eq res outer)) (eq (cdr cur) inner))))";
    assert_eq!(evaluated(&mut vm, eval_ident), "(t t)");
    // Quoted `(t . [closure])` wrapped 254 deep still rejects in Datum::Source.
    let closure = vm.eval_source_raw("(lambda (y) y)").unwrap();
    let vec_cl = vm.allocate_object(Object::Vector(vec![closure]));
    let dotted_cl = vm.alloc_cons(Value::TRUE, vec_cl);
    let wrapped_cl = wrap_lists(&mut vm, dotted_cl, 254);
    let quoted_cl = vm.list_value(&[quote, wrapped_cl]);
    assert!(vm.source_form(quoted_cl, 0).is_err());
    // Backquoted `(a . [(a . [... ,x])])` nested 127 deep expands `,x` to 42.
    let bq_src = r"(let* ((d (list '\, 'x)) (i 0))
        (while (< i 127) (setq d (cons 'a (vector d)) i (1+ i)))
        (let ((v (car (cdr (eval (list 'let '((x 42)) (list '\` (list 'quote d))))))))
          (while (consp v) (setq v (if (eq (car v) 'a) (aref (cdr v) 0) (car v)))) v))";
    assert_eq!(evaluated(&mut vm, bq_src), "42");
}

#[test]
fn spellable_preserves_backquote_expansion_and_non_aliasing_on_large_shared_datums() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude_raw().unwrap();
    let eval_big = r"(let* ((big (make-list 40000 'k))
                            (form (list '\` (list 'quote (list (list '\, 'x) big big))))
                            (v (eval (list 'let '((x 42)) form))))
                       (list (car v) (car (car (cdr v)))))";
    assert_eq!(evaluated(&mut vm, eval_big), "(quote 42)");
    let macro_big = r"(progn
                        (fset 'r1-bq-big (cons 'macro (lambda ()
                          (let ((big (make-list 40000 'k)))
                            (list '\` (list 'quote (list (list '\, 'x) big big)))))))
                        (let ((v (eval '(let ((x 42)) (r1-bq-big)))))
                          (list (car v) (car (car (cdr v))))))";
    assert_eq!(evaluated(&mut vm, macro_big), "(quote 42)");
    let tiny_shared = r"(let* ((s (list 'a))
                               (form (list '\` (list 'quote (cons (list '\, 'x) (cons s (cons s (make-list 70000 1)))))))
                               (v (eval (list 'let '((x 42)) form))))
                          (list (car v) (car (car (cdr v)))))";
    assert_eq!(evaluated(&mut vm, tiny_shared), "(quote 42)");
    let vec_no_alias = r"(let* ((big (make-list 40000 1))
                                (v (vector big big))
                                (r (eval (list 'progn v))))
                           (aset r 0 'mutated)
                           (list (eq (aref v 0) big) (not (eq r v))))";
    assert_eq!(evaluated(&mut vm, vec_no_alias), "(t t)");
    vm.eval_source_raw("(setq r1-big (make-list 40000 1))").unwrap();
    vm.eval_source_raw("(fset 'r1-quote-big (cons 'macro (lambda () (list 'quote (list r1-big r1-big)))))").unwrap();
    let macro_no_alias = r"(let ((r (r1-quote-big)))
                             (setcar (car r) 'mutated)
                             (list (eq (car r1-big) 1) (not (eq (car r) r1-big))))";
    assert_eq!(evaluated(&mut vm, macro_no_alias), "(t t)");
}

#[test]
fn reader_labels_preserve_nested_shadowing_and_errors() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude_raw().unwrap();
    assert_eq!(
        evaluated(&mut vm, r#"(let ((x (read "(#1=[1 #2=[2 #3=[3]]] #1# #2# #3#)")))
            (list (eq (nth 0 x) (nth 1 x))
                  (eq (aref (nth 0 x) 1) (nth 2 x))
                  (eq (aref (aref (nth 0 x) 1) 1) (nth 3 x))))"#),
        "(t t t)"
    );
    assert_eq!(
        evaluated(&mut vm, r##"(condition-case e (read "#1=#1#") (invalid-read-syntax (car (cdr e))))"##),
        r#""nonsensical self-reference""#
    );
    assert_eq!(
        evaluated(&mut vm, r##"(condition-case e (read "#1=[#2=#2#]") (invalid-read-syntax (car (cdr e))))"##),
        r#""nonsensical self-reference""#
    );
    assert_eq!(
        evaluated(&mut vm, r##"(let ((v (read "#1=[#1# #1=[a]]")))
            (list (eq (aref v 0) v) (equal (aref v 1) [a])))"##),
        "(t t)"
    );
    assert_eq!(
        evaluated(&mut vm, r#"(let* ((x (read "(#1=[#1=[#1#] #1#] #1#)"))
                                      (outer (nth 0 x))
                                      (inner (aref outer 0)))
            (list (eq (aref inner 0) inner)
                  (eq (aref outer 1) inner)
                  (eq (nth 1 x) inner)
                  (not (eq outer inner))))"#),
        "(t t t t)"
    );
}

#[test]
fn reader_labels_preserve_aliases_records_and_moving_gc() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude_raw().unwrap();
    assert_eq!(
        evaluated(&mut vm, r#"(let ((x (read "(#1=#2=[#1#] #1# #2#)")))
            (list (eq (nth 0 x) (aref (nth 0 x) 0))
                  (eq (nth 0 x) (nth 1 x))
                  (eq (nth 0 x) (nth 2 x))))"#),
        "(t t t)"
    );
    assert_eq!(
        evaluated(&mut vm, r##"(let ((v (read "#1=[a (b . #1#) #s(tag #1# plain) #2=[#1#] #2#]")))
            (list (eq (aref v 0) 'a)
                  (eq (cdr (aref v 1)) v)
                  (eq (aref (aref v 2) 1) v)
                  (eq (aref (aref v 2) 2) 'plain)
                  (eq (aref v 3) (aref v 4))
                  (eq (aref (aref v 3) 0) v)))"##),
        "(t t t t t t)"
    );
    let stream_expr = r#"(let* ((s "(#1=[a (b . #1#) #s(tag #1# plain) #2=[#1#] #2#] #1# #3=[#3# #3=[z]] #3#)")
                                 (i 0)
                                 (v (read (lambda (&optional c)
                                            (if c (setq i (1- i))
                                              (if (< i (length s)) (prog1 (aref s i) (setq i (1+ i))) nil))))))
                            (list (eq (nth 0 v) (nth 1 v))
                                  (eq (cdr (aref (nth 0 v) 1)) (nth 0 v))
                                  (eq (aref (aref (nth 0 v) 2) 1) (nth 0 v))
                                  (eq (aref (aref (nth 0 v) 3) 0) (nth 0 v))
                                  (eq (aref (nth 2 v) 0) (nth 2 v))
                                  (eq (aref (nth 2 v) 1) (nth 3 v))))"#;
    vm.set_gc_moving(true);
    vm.set_gc_verify(true);
    vm.set_gc_stress(1);
    let res = evaluated(&mut vm, stream_expr);
    vm.set_gc_stress(0);
    vm.set_gc_verify(false);
    vm.set_gc_moving(false);
    assert_eq!(res, "(t t t t t t)");
}

/// Leaf GC write-barrier test for `substitute` cons stores (`set_car` and `set_cdr`):
/// promotes ONLY the cons holder to old, substitutes a young vector into it, roots
/// ONLY the old cons, and runs a real minor GC with GC verification on.
#[test]
fn reader_substitute_cons_write_barriers_survive_minor_gc() {
    for in_car in [true, false] {
        let mut vm = Vm::new();
        vm.set_gc_minor(true);
        vm.set_gc_verify(true);
        let mark = vm.mutator.external_roots.len();
        let slot = build::label(&mut vm, ());
        let hole = vm.mutator.external_roots[slot];
        let holder = if in_car { vm.alloc_cons(hole, Value::TRUE) } else { vm.alloc_cons(Value::TRUE, hole) };
        vm.mutator.external_roots.push(holder);
        assert!(vm.collect_minor(&[]), "minor GC must promote cons holder to old");
        let holder = vm.mutator.external_roots[slot + 1];
        let young_whole = vm.allocate_object(Object::Vector(vec![holder]));
        vm.mutator.external_roots.push(young_whole);
        build::labelled(&mut vm, (slot, slot + 2, true)).unwrap();
        vm.mutator.external_roots.truncate(mark);
        vm.mutator.external_roots.push(holder);
        assert!(vm.collect_minor(&[]), "minor GC must trace young vector through old cons barrier");
        let (car, cdr) = vm.cons_pair(holder).unwrap();
        let target = if in_car { car } else { cdr };
        assert!(
            matches!(vm.object(target), Ok(Object::Vector(items)) if items.as_slice() == [holder]),
            "cons barrier failed (in_car={in_car})"
        );
    }
}

/// Leaf GC write-barrier test for `substitute` vector and record stores (`update_element`):
/// promotes ONLY the old vector or record holder, substitutes a young vector into it,
/// roots ONLY that old holder, and runs a real minor GC with GC verification on.
#[test]
fn reader_substitute_slot_object_write_barriers_survive_minor_gc() {
    for is_record in [false, true] {
        let mut vm = Vm::new();
        vm.set_gc_minor(true);
        vm.set_gc_verify(true);
        let mark = vm.mutator.external_roots.len();
        let slot = build::label(&mut vm, ());
        let hole = vm.mutator.external_roots[slot];
        let holder = if is_record {
            let tag = vm.intern("tag");
            vm.allocate_record(vec![tag, hole]).unwrap()
        } else {
            vm.allocate_object(Object::Vector(vec![hole]))
        };
        vm.mutator.external_roots.push(holder);
        assert!(vm.collect_minor(&[]), "minor GC must promote holder to old");
        let holder = vm.mutator.external_roots[slot + 1];
        let young_whole = vm.allocate_object(Object::Vector(vec![holder]));
        vm.mutator.external_roots.push(young_whole);
        build::labelled(&mut vm, (slot, slot + 2, true)).unwrap();
        vm.mutator.external_roots.truncate(mark);
        vm.mutator.external_roots.push(holder);
        assert!(vm.collect_minor(&[]), "minor GC must trace young vector through old slot barrier");
        let target = match vm.object(holder) {
            Ok(Object::Record(items)) if is_record => items[1],
            Ok(Object::Vector(items)) if !is_record => items[0],
            _ => panic!("unexpected holder object"),
        };
        assert!(
            matches!(vm.object(target), Ok(Object::Vector(items)) if items.as_slice() == [holder]),
            "slot object barrier failed (is_record={is_record})"
        );
    }
}

#[test]
fn spellable_reopened_tail_and_nested_reopen_stay_linear() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude_raw().unwrap();
    // Astra fa1cc51b: shared tail holding 4000 repeated cons cells must not
    // rebuild the reopened membership set per memo hit.
    assert_eq!(
        evaluated(&mut vm, "(let* ((tail (make-list 4000 (list 'x))) \
                                   (v (vector tail (cons 'a tail)))) \
                              (length (aref (eval (list 'progn v)) 1)))"),
        "4001",
    );
    // Opus 4cc0b27b: 120 nested levels reopening a finished tail above a 40k
    // unvisited payload must not re-walk the payload at each level.
    let mut a = vm.list_value(&vec![Value::TRUE; 40_000]);
    for _ in 0..120 {
        let x = vm.list_value(&[Value::TRUE]);
        let l = vm.alloc_cons(Value::TRUE, x);
        let r = vm.alloc_cons(a, x);
        a = vm.list_value(&[l, r]);
    }
    assert!(vm.spellable(a, 1, false));
}
