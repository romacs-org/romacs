use romacs_vm::Vm;

#[test]
fn concat_keeps_plist_order_with_independent_copies() {
    let mut vm = Vm::new();
    let result = vm.eval_source("(let ((a (propertize \"ab\" 'face 'a 'key 1))
                                       (b (propertize \"cd\" 'key 2 'face 'b)))
          (let ((out (concat a \"gap\" b)))
            (put-text-property 0 1 'face 'changed a)
            (list (text-properties-at 0 out) (text-properties-at 2 out)
                  (text-properties-at 5 out) (get-text-property 0 'face a))))").unwrap().display().unwrap();
    assert_eq!(result, "((face a key 1) nil (key 2 face b) changed)");
}

#[test]
fn concat_preserves_properties_at_ascii_and_unicode_offsets() {
    let mut vm = Vm::new();
    vm.set_collection_floor(1);
    for source in [
        "(let* ((s (propertize \"ab\" 'face 'keyword)) (r (concat [4194303] s \"z\"))) (list (get-text-property 0 'face r) (get-text-property 1 'face r) (get-text-property 2 'face r) (get-text-property 3 'face r) (get-text-property 0 'face s)))",
        "(let* ((s (propertize \"ab\" 'face 'keyword)) (r (concat '(4194303) s \"z\"))) (list (get-text-property 0 'face r) (get-text-property 1 'face r) (get-text-property 2 'face r) (get-text-property 3 'face r) (get-text-property 0 'face s)))",
        "(let* ((s (propertize \"ab\" 'face 'keyword)) (r (concat \"x\" s \"z\"))) (list (get-text-property 0 'face r) (get-text-property 1 'face r) (get-text-property 2 'face r) (get-text-property 3 'face r) (get-text-property 0 'face s)))",
        "(let* ((s (propertize (string-as-unibyte \"ab\") 'face 'keyword)) (r (concat \"λ\" s \"z\"))) (list (get-text-property 0 'face r) (get-text-property 1 'face r) (get-text-property 2 'face r) (get-text-property 3 'face r) (get-text-property 0 'face s)))",
        "(let* ((s (propertize \"λ雪\" 'face 'keyword)) (r (concat \"😀\" s \"z\"))) (list (get-text-property 0 'face r) (get-text-property 1 'face r) (get-text-property 2 'face r) (get-text-property 3 'face r) (get-text-property 0 'face s)))",
        "(let* ((s (propertize \"ab\" 'face 'keyword)) (r (concat '(120) nil s [122]))) (list (get-text-property 0 'face r) (get-text-property 1 'face r) (get-text-property 2 'face r) (get-text-property 3 'face r) (get-text-property 0 'face s)))",
    ] {
        let result = vm.eval_source(source).unwrap().display().unwrap();
        assert_eq!(result, "(nil keyword keyword nil keyword)", "CONCAT_RETAINS_PROPERTY_RANGES: {source}");
    }
    for prefix in ["[4194303]", "'(4194303)"] {
        vm.eval_source(&format!("(setq raw-source (propertize \"ab\" 'payload (list 42)) raw-result (concat {prefix} raw-source)) (garbage-collect)")).unwrap();
        assert_eq!(vm.eval_source("(list (get-text-property 0 'payload raw-result) (get-text-property 1 'payload raw-result) (get-text-property 2 'payload raw-result) (get-text-property 0 'payload raw-source))").unwrap().display().unwrap(), "(nil (42) (42) (42))", "CONCAT_RAW_PREFIX_PROPERTY_GC: {prefix}");
    }
    vm.eval_source("(setq kept (concat \"x\" (propertize \"λ\" 'payload (list 42)) \"z\")) (garbage-collect)").unwrap();
    assert_eq!(vm.eval_source("(get-text-property 1 'payload kept)").unwrap().display().unwrap(), "(42)", "CONCAT_PROPERTY_VALUE_IS_ROOTED");
}

#[test]
fn concat_widens_octets_and_carries_properties_across_mixed_widths() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    let result = vm.eval_source(r#"(let ((part (unibyte-string ?a 128 ?b 255 ?c)))
          (put-text-property 0 2 'face 'early part)
          (put-text-property 3 5 'face 'late part)
          (let ((out (concat [955] part "λ")))
            (list (length out) (string-bytes out) (aref out 2) (aref out 4)
              (mapcar (lambda (pos) (get-text-property pos 'face out)) '(0 1 2 3 4 5 6)))))"#)
        .unwrap().display().unwrap();
    assert_eq!(result, "(7 11 4194176 4194303 (nil early early nil late late nil))");
}

#[test]
fn concat_crosses_inline_byte_and_argument_limits() {
    let mut vm = Vm::new();
    // INLINE_BYTES is 38. Cross it with the last part.
    for size in [37, 38, 39] {
        let source = format!(r#"(let ((s (make-string {} ?x))) (concat "a" s "b"))"#, size - 2);
        let result = vm.eval_source(&source).unwrap().display().unwrap();
        assert_eq!(result, format!(r#""a{}b""#, "x".repeat(size - 2)));
    }
    let result = vm.eval_source(r#"
      (let ((a (copy-sequence "a")) (p (propertize "b" 'face 'bold)))
        (set-text-properties 0 1 nil p)
        (let ((out (concat a p a)))
          (list (concat) (concat "" a "") (concat "" "")
                (concat a a a a a a a "b") (concat a a a a a a a "b" a)
                out (text-properties-at 1 out))))"#).unwrap();
    assert_eq!(result.display().unwrap(), r#"("" "a" "" "aaaaaaab" "aaaaaaaba" "aba" nil)"#);
}

#[test]
fn concat_preserves_multibyte_ascii_and_widens_only_mixed_octets() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    let result = vm.eval_source(r#"
      (let* ((a (copy-sequence "a")) (m (string-to-multibyte a))
             (raw (unibyte-string 255)) (u (concat a raw a)) (mixed (concat m raw)))
        (list (multibyte-string-p a) (multibyte-string-p m)
              (concat m a) (multibyte-string-p (concat a m))
              (multibyte-string-p (concat m a a a a a a a a))
              (multibyte-string-p (concat (make-string 38 ?x) m))
              (multibyte-string-p u) (string-bytes u) (aref u 1)
              (multibyte-string-p mixed) (aref mixed 1)))"#).unwrap();
    assert_eq!(result.display().unwrap(), r#"(nil t "aa" t t t nil 3 255 nil 255)"#);
}

#[test]
fn ascii_is_neutral_for_high_bytes_across_string_joins() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    for join in [
        "(concat prefix tail)",
        r#"(mapconcat #'identity (list prefix tail) "")"#,
        r#"(format "%s%s" prefix tail)"#,
        r#"(let ((s (concat prefix "x"))) (string-match "x" s) (replace-match tail t t s))"#,
        r#"(romacs--string-replace "x" tail (concat prefix "x"))"#,
    ] {
        for (prefix, tail, expected) in [
            ("ascii", r#""\377""#, "(nil 97 255)"),
            ("ascii", "(char-to-string 4194303)", "(nil 97 255)"),
            (r#""\377""#, "ascii", "(nil 255 97)"),
            (r#""λ""#, r#""\377""#, "(t 955 4194303)"),
            ("ascii", "mutated", "(t 97 98)"),
            ("mutated", "ascii", "(t 98 97)"),
            ("mutated", "mutated", "(nil 98 98)"),
        ] {
            let form = format!(r#"
                (let ((ascii (string-to-multibyte "a")) (mutated (unibyte-string 255)))
                  (aset mutated 0 ?b)
                  (let* ((prefix {prefix}) (tail {tail}) (s {join}))
                    (list (multibyte-string-p s) (aref s 0) (aref s 1))))"#);
            let result = vm.eval_source(&form).unwrap().display().unwrap();
            assert_eq!(result, expected, "{form}");
        }
    }
}

#[test]
fn ascii_template_and_separator_do_not_promote_octets() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    let result = vm.eval_source(r#"
      (let ((tpl (string-to-multibyte "a%s")) (a (string-to-multibyte "a")))
        (list (multibyte-string-p (format tpl "b"))
              (vconcat (format tpl "\377"))
              (vconcat (format (string-to-multibyte "%c") 4194303))
              (vconcat (mapconcat #'identity '("x" "\377") a))
              (vconcat (mapconcat #'identity (list a "z") "\377"))))"#).unwrap();
    assert_eq!(result.display().unwrap(), "(t [97 255] [255] [120 97 255] [97 255 122])");
}

#[test]
fn concat_classifies_character_sequences_and_remaps_byte_properties() {
    let mut vm = Vm::new();
    let result = vm.eval_source(r#"
      (let* ((a (string-to-multibyte "a"))
             (raw (propertize (char-to-string 4194303) 'face 'raw))
             (out (concat a [4194303] '(4194303) raw (propertize "z" 'face 'end))))
        (list (multibyte-string-p (concat a [98] '(99)))
              (multibyte-string-p (concat [98] '(99)))
              (vconcat (concat a [4194303])) (vconcat (concat a '(4194303)))
              (multibyte-string-p out) (vconcat out)
              (get-text-property 3 'face out) (get-text-property 4 'face out)
              (vconcat (concat [955] raw)) (vconcat (concat raw '(955)))))"#).unwrap();
    assert_eq!(result.display().unwrap(), "(t nil [97 255] [97 255] nil [97 255 255 255 122] raw end [955 4194303] [4194303 955])");
}

#[test]
fn concat_keeps_meta_key_after_ascii_control_prefix() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    let result = vm.eval_source(r#"
        (let ((map (make-sparse-keymap)))
          (define-key map (concat (string-to-multibyte "\C-x") "\M-a") 'hit)
          (lookup-key map [?\C-x ?\M-a]))"#).unwrap();
    assert_eq!(result.display().unwrap(), "hit");
}
