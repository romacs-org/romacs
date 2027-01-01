;;; string-ops-tests.el --- Tests for native core string primitives -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Verify `string-replace', `subst-char-in-string', `split-string', and
;; `replace-regexp-in-string' against all Refuter 3B invariants: identity,
;; mutability, multibyte/unibyte reconciliation, text properties, match data,
;; advice/cl-letf wrappability, scaling, and edge cases.

;;; Code:

(require 'ert)

(ert-deftest string-ops-string-replace-core ()
  "Verify `string-replace' identity, errors, multibyte, and properties."
  (should (equal (string-replace "foo" "bar" "foo-foo-baz") "bar-bar-baz"))
  (should (equal (string-replace "aa" "X" "aaaaa") "XXa"))
  (should (equal (string-replace "a" "" "aaa") ""))
  ;; Non-string TO-STRING (nil / vector / list) preserves Base behavior (B3BO-F2).
  (should (equal (string-replace "a" nil "abc") "bc"))
  (let ((s (copy-sequence "abc")))
    (should (eq s (string-replace "x" nil s))))
  (should (equal (string-replace "a" [?X] "aba") "XbX"))
  ;; Zero matches returns eq-identical in-string.
  (let ((s (copy-sequence "unchanged")))
    (should (eq s (string-replace "xyz" "123" s))))
  ;; Empty from-string signals (wrong-length-argument 0).
  (should (equal (condition-case err
                     (string-replace "" "x" "abc")
                   (wrong-length-argument err))
                 '(wrong-length-argument 0)))
  ;; Case-sensitive and does not touch match-data.
  (string-match "b" "abc")
  (should (equal (string-replace "A" "X" "aaa") "aaa"))
  (should (equal (match-data t) '(1 2)))
  ;; Non-ASCII multibyte needle in unibyte haystack returns eq-identical haystack.
  (let ((u (unibyte-string ?a 200 ?b)))
    (should (eq u (string-replace "λ" "x" u))))
  ;; Unibyte non-ASCII needle in multibyte haystack widens via unibyte-to-char.
  (let* ((in (string ?a (+ #x3fff00 200) ?b))
         (out (string-replace (unibyte-string 200) "X" in)))
    (should (equal out "aXb"))
    (should (multibyte-string-p out)))
  ;; Unibyte haystack + multibyte replacement promotes and widens raw bytes.
  (let ((out (string-replace "a" "λ" (unibyte-string ?a 200 ?b))))
    (should (multibyte-string-p out))
    (should (= (length out) 3))
    (should (= (aref out 0) ?λ))
    (should (= (aref out 1) (+ #x3fff00 200)))
    (should (= (aref out 2) ?b)))
  ;; Multibyte haystack fully replaced by unibyte to-string stays unibyte.
  (let ((out (string-replace "a" (string-to-unibyte "x") (string-to-multibyte "aa")))
        (out2 (string-replace "λ" (string-to-unibyte "x") "λλ")))
    (should (equal out "xx"))
    (should-not (multibyte-string-p out))
    (should (equal out2 "xx"))
    (should-not (multibyte-string-p out2)))
  ;; Partially propertized unibyte non-ASCII slices widen without dropping bytes (B3B-4-F1).
  (dolist (span '((0 . 1) (1 . 2) (2 . 3)))
    (let ((u (unibyte-string ?a 200 ?b)))
      (put-text-property (car span) (cdr span) 'face 'bold u)
      (let ((out (string-replace "a" "λ" u)))
        (should (multibyte-string-p out))
        (should (= (length out) 3))
        (should (= (aref out 0) ?λ))
        (should (= (aref out 1) (+ #x3fff00 200)))
        (should (= (aref out 2) ?b))
        (should (eq (get-text-property 1 'face out) (and (= (car span) 1) 'bold)))
        (should (eq (get-text-property 2 'face out) (and (= (car span) 2) 'bold))))))
  ;; Preserves text properties on both in-string slices and to-string.
  (let ((in (copy-sequence "abXcdXef"))
        (to (copy-sequence "YY")))
    (put-text-property 0 8 'face 'bold in)
    (put-text-property 0 2 'face 'italic to)
    (let ((out (string-replace "X" to in)))
      (should (equal (substring-no-properties out) "abYYcdYYef"))
      (should (eq (get-text-property 0 'face out) 'bold))
      (should (eq (get-text-property 2 'face out) 'italic))
      (should (eq (get-text-property 4 'face out) 'bold))
      (should (eq (get-text-property 6 'face out) 'italic))
      (should (eq (get-text-property 8 'face out) 'bold)))))

(ert-deftest string-ops-subst-char-in-string-core ()
  "Verify `subst-char-in-string' copy/inplace, properties, and frozen rules."
  ;; Copy mode never returns eq, even when no character matches.
  (let* ((s (copy-sequence "aλb"))
         (_ (put-text-property 0 1 'tag 'first s))
         (_ (put-text-property 1 2 'tag 'mid s))
         (_ (put-text-property 2 3 'tag 'last s))
         (same (subst-char-in-string ?z ?q s))
         (wider (subst-char-in-string ?a ?雪 s))
         (narrower (subst-char-in-string ?λ ?x s)))
    (should-not (eq same s))
    (should (equal-including-properties same s))
    (should-not (eq wider s))
    (should (equal (substring-no-properties wider) "雪λb"))
    (should (eq (get-text-property 0 'tag wider) 'first))
    (should (eq (get-text-property 1 'tag wider) 'mid))
    (should (eq (get-text-property 2 'tag wider) 'last))
    (should (equal (substring-no-properties narrower) "axb"))
    (should (eq (get-text-property 0 'tag narrower) 'first))
    (should (eq (get-text-property 1 'tag narrower) 'mid))
    (should (eq (get-text-property 2 'tag narrower) 'last)))
  ;; Unibyte copy with tochar > 255 promotes to multibyte and preserves props.
  (let* ((u (unibyte-string ?a 200 ?b))
         (_ (put-text-property 0 1 'k 1 u))
         (_ (put-text-property 1 2 'k 2 u))
         (_ (put-text-property 2 3 'k 3 u))
         (res (subst-char-in-string ?a ?λ u)))
    (should (multibyte-string-p res))
    (should (= (aref res 0) ?λ))
    (should (= (aref res 1) (+ #x3fff00 200)))
    (should (= (aref res 2) ?b))
    (should (eq (get-text-property 0 'k res) 1))
    (should (eq (get-text-property 1 'k res) 2))
    (should (eq (get-text-property 2 'k res) 3)))
  ;; In-place mutates and returns eq-identical value.
  (let ((s (copy-sequence "aλb")))
    (put-text-property 0 1 'p 'a s)
    (put-text-property 2 3 'p 'b s)
    (let ((ret (subst-char-in-string ?a ?雪 s t)))
      (should (eq ret s))
      (should (equal (substring-no-properties s) "雪λb"))
      (should (eq (get-text-property 0 'p s) 'a))
      (should (eq (get-text-property 2 'p s) 'b))))
  ;; Unibyte in-place rejects > 255 when matching, succeeds when not matching.
  (should-error (subst-char-in-string ?a ?λ (unibyte-string ?a ?b) t))
  (let ((u (unibyte-string ?a ?b)))
    (should (eq u (subst-char-in-string ?z ?λ u t))))
  ;; Frozen string cannot be mutated in place when matching (including unibyte > 255).
  (let ((f (freeze (copy-sequence "abc")))
        (fu (freeze (unibyte-string ?a ?b))))
    (should-error (subst-char-in-string ?a ?b f t))
    (should (equal f "abc"))
    (let ((err (condition-case e (subst-char-in-string ?a ?λ fu t) (error e))))
      (should (string-match-p "read-only" (error-message-string err)))))
  ;; Partially propertized unibyte promotion preserves tail bytes and properties.
  (let ((u (unibyte-string ?a 200 ?b)))
    (put-text-property 0 1 'k 'head u)
    (let ((res (subst-char-in-string ?a ?λ u)))
      (should (multibyte-string-p res))
      (should (= (length res) 3))
      (should (= (aref res 0) ?λ))
      (should (= (aref res 1) (+ #x3fff00 200)))
      (should (= (aref res 2) ?b))
      (should (eq (get-text-property 0 'k res) 'head))
      (should-not (get-text-property 1 'k res))))
  ;; Does not touch match-data.
  (string-match "b" "abc")
  (subst-char-in-string ?a ?x "aaa")
  (should (equal (match-data t) '(1 2))))

(ert-deftest string-ops-split-string-core ()
  "Verify `split-string' default/literal/regexp/empty-match/trim/match-data."
  (should (equal (split-string "  a  b\tc\nd  ") '("a" "b" "c" "d")))
  (should (equal (match-data t) '(10 12)))
  (should (equal (split-string "  a  b  " split-string-default-separators)
                 '("" "a" "b" "")))
  (should (equal (split-string "abc" "") '("" "a" "b" "c" "")))
  (should (equal (split-string "" "x") '("")))
  (should (equal (split-string "" "x" t) nil))
  (should (equal (split-string "" "") '("" "")))
  (should (equal (split-string "a,b,,c" ",") '("a" "b" "" "c")))
  (should (equal (split-string "a,b,,c" "," t) '("a" "b" "c")))
  ;; No match returns eq-identical string.
  (let ((s (copy-sequence "plain")))
    (should (eq s (car (split-string s ",")))))
  ;; Alias `string-split' works identically.
  (should (equal (string-split "a:b:c" ":") '("a" "b" "c")))
  ;; Dynamic `split-string-default-separators' override.
  (let ((split-string-default-separators ":+"))
    (should (equal (split-string "::a::b::") '("a" "b"))))
  ;; Respects `inhibit-changing-match-data'.
  (string-match "z" "xz")
  (let ((inhibit-changing-match-data t))
    (should (equal (split-string "a,b,c" ",") '("a" "b" "c")))
    (should (equal (split-string "a1b2c" "[0-9]+") '("a" "b" "c")))
    (should (equal (match-data t) '(1 2))))
  ;; Respects current buffer syntax-table (\\s-+), case-fold-search, and spaces.
  (with-temp-buffer
    (let ((st (copy-syntax-table (standard-syntax-table))))
      (modify-syntax-entry ?_ " " st)
      (set-syntax-table st)
      (should (equal (split-string "foo__bar_baz" "\\s-+") '("foo" "bar" "baz")))))
  (let ((case-fold-search t))
    (should (equal (split-string "aXbxc" "x") '("a" "b" "c"))))
  (let ((case-fold-search nil))
    (should (equal (split-string "aXbxc" "x") '("aXb" "c"))))
  (let ((search-spaces-regexp "-+"))
    (should (equal (split-string "a--b-c" " ") '("a" "b" "c"))))
  ;; Preserves text properties on pieces.
  (let ((s (copy-sequence "ab,cd")))
    (put-text-property 0 2 'face 'bold s)
    (put-text-property 3 5 'face 'italic s)
    (let ((parts (split-string s ",")))
      (should (eq (get-text-property 0 'face (nth 0 parts)) 'bold))
      (should (eq (get-text-property 0 'face (nth 1 parts)) 'italic))))
  ;; Trim path stays in Elisp and continues to work.
  (should (equal (split-string " a , b , " "," t " ") '("a" "b"))))

(ert-deftest string-ops-replace-regexp-in-string-core ()
  "Verify `replace-regexp-in-string' semantics, match-data, start, and rep fn."
  ;; Empty match advance matches subr.el ("xaxb", not "xaxbx").
  (should (equal (replace-regexp-in-string "" "x" "ab") "xaxb"))
  ;; Start parameter omits prefix; start == len skips string-match; out of range errors.
  (should (equal (replace-regexp-in-string "a" "X" "ababa" nil nil nil 2) "XbX"))
  (should (equal (replace-regexp-in-string "[" "X" "abc" nil nil nil 3) ""))
  (should (equal (replace-regexp-in-string "b" "X" "abc" nil nil nil -2) "Xc"))
  (should-error (replace-regexp-in-string "a" "X" "abc" nil nil nil 4) :type 'args-out-of-range)
  (should-error (replace-regexp-in-string "a" "X" "abc" nil nil nil -4) :type 'args-out-of-range)
  ;; Case adaptation, fixedcase, literal, backrefs, subexp.
  (should (equal (replace-regexp-in-string "foo" "bar" "FOO Foo foo") "BAR Bar bar"))
  (should (equal (replace-regexp-in-string "foo" "bar" "FOO Foo foo" t) "bar bar bar"))
  (should (equal (replace-regexp-in-string "\\(a\\)b" "<\\&-\\1-\\9-\\\\>" "zab!" t)
                 "z<ab-a--\\>!"))
  (should (equal (replace-regexp-in-string "a" "\\&" "a" t t) "\\&"))
  (should (equal (replace-regexp-in-string "\\(foo\\).*\\'" "bar" " foo foo" nil nil 1)
                 " bar foo"))
  ;; Unicode case adaptation (Greek).
  (should (equal (mapcar (lambda (s) (replace-regexp-in-string "οδος" "δρόμος" s))
                         '("ΟΔΟΣ" "Οδοσ" "οδος"))
                 '("ΔΡΌΜΟΣ" "Δρόμος" "δρόμος")))
  ;; Text properties preserved on unmatched and replacement spans.
  (let ((in (copy-sequence "abXcd"))
        (rep (copy-sequence "YY")))
    (put-text-property 0 5 'face 'bold in)
    (put-text-property 0 2 'face 'italic rep)
    (let ((out (replace-regexp-in-string "X" rep in t t)))
      (should (equal (substring-no-properties out) "abYYcd"))
      (should (eq (get-text-property 0 'face out) 'bold))
      (should (eq (get-text-property 2 'face out) 'italic))
      (should (eq (get-text-property 4 'face out) 'bold))))
  ;; Partially propertized unibyte non-ASCII slices widen without dropping bytes (B3B-4-F1).
  (dolist (span '((0 . 1) (1 . 2) (2 . 3)))
    (let ((u (unibyte-string ?a 200 ?b)))
      (put-text-property (car span) (cdr span) 'face 'bold u)
      (let ((out (replace-regexp-in-string "a" "λ" u t t)))
        (should (multibyte-string-p out))
        (should (= (length out) 3))
        (should (= (aref out 0) ?λ))
        (should (= (aref out 1) (+ #x3fff00 200)))
        (should (= (aref out 2) ?b))
        (should (eq (get-text-property 1 'face out) (and (= (car span) 1) 'bold)))
        (should (eq (get-text-property 2 'face out) (and (= (car span) 2) 'bold))))))
  ;; Cased unibyte non-literal rep without backrefs preserves text properties (B3B-4-F3).
  (let ((rep (string-to-unibyte "b\\\\ar")))
    (put-text-property 0 (length rep) 'face 'italic rep)
    (let ((out (replace-regexp-in-string "foo" rep (string-to-multibyte "FOO"))))
      (should (equal (substring-no-properties out) "B\\AR"))
      (should (eq (get-text-property 0 'face out) 'italic))
      (should (eq (get-text-property 3 'face out) 'italic))))
  ;; Exact save-match-data on success AND on error.
  (string-match "k" "xkz")
  (should (equal (replace-regexp-in-string "a" "b" "aaa") "bbb"))
  (should (equal (match-data t) '(1 2)))
  (should-error (replace-regexp-in-string "[" "b" "aaa") :type 'invalid-regexp)
  (should (equal (match-data t) '(1 2)))
  (should-error (replace-regexp-in-string "a" "\\x" "aaa") :type 'error)
  (should (equal (match-data t) '(1 2)))
  ;; Function REP stays on Elisp path and works.
  (should (equal (replace-regexp-in-string "[0-9]+"
                                           (lambda (m) (number-to-string (1+ (string-to-number m))))
                                           "a1b22c")
                 "a2b23c")))

(ert-deftest string-ops-advice-and-large-scaling ()
  "Verify public wrappers support `advice-add' and handle 50k+ strings fast."
  (let* ((seen 0)
         (hook (lambda (fn &rest args)
                 (setq seen (1+ seen))
                 (apply fn args))))
    (advice-add 'string-replace :around hook)
    (unwind-protect
        (should (equal (string-replace "a" "b" "aba") "bbb"))
      (advice-remove 'string-replace hook))
    (should (= seen 1)))
  ;; Large 50k+ string checks.
  (let* ((big (mapconcat (lambda (_) "alpha,beta") (make-list 5000 nil) ","))
         (rep (string-replace "," ";" big))
         (sub (subst-char-in-string ?, ?| big))
         (parts (split-string big ","))
         (re (replace-regexp-in-string "," ":" big t t)))
    (should (= (length rep) (length big)))
    (should (= (length sub) (length big)))
    (should (= (length parts) 10000))
    (should (= (length re) (length big)))
    (should (equal (car parts) "alpha"))
    (should (equal (car (last parts)) "beta"))))

(provide 'string-ops-tests)
;;; string-ops-tests.el ends here
