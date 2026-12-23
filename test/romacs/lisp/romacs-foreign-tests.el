;;; romacs-foreign-tests.el --- C functions called from Lisp  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'romacs-foreign)

(define-foreign-library romacs-foreign-tests--libm "no-such-library.so" "libm.so.6")
(define-foreign romacs-foreign-tests--cos (romacs-foreign-tests--libm "cos") :double "X's cosine." (x :double))
(define-foreign romacs-foreign-tests--strlen (nil "strlen") :size nil (text :string))
(define-foreign romacs-foreign-tests--getenv (nil "getenv") :string nil (name :string))
(define-foreign romacs-foreign-tests--div (nil "div") (:struct :int :int) nil (n :int) (by :int))
(define-foreign romacs-foreign-tests--abs (nil "abs") :int nil (n :int))

(ert-deftest romacs-foreign-calls-the-first-library-that-opens ()
  (should (= 1.0 (romacs-foreign-tests--cos 0)))
  (should (= -1.0 (romacs-foreign-tests--cos float-pi))))

(ert-deftest romacs-foreign-passes-and-returns-strings ()
  (should (= 5 (romacs-foreign-tests--strlen "hello")))
  (should (= 8 (romacs-foreign-tests--strlen "καλη")))
  (should (equal (getenv "HOME") (romacs-foreign-tests--getenv "HOME")))
  (should-not (romacs-foreign-tests--getenv "ROMACS_FOREIGN_NO_SUCH_VARIABLE")))

(ert-deftest romacs-foreign-reads-a-result-inside-an-argument ()
  "`strchr' points into its argument, which lives until the result is read."
  (let ((text (concat (make-string 100 ?a) "bc")))
    (should (equal "bc" (car (foreign-call '(nil . "strchr") :string [:string :int] text ?b))))
    (should-not (car (foreign-call '(nil . "strchr") :string [:string :int] text ?z)))))

(ert-deftest romacs-foreign-writes-only-the-copy-of-an-argument ()
  "C may write through a `:string' or `:bytes' argument, a copy Lisp never sees."
  (dolist (type '(:string :bytes))
    (let ((text (copy-sequence "hello\0")))
      (when (eq type :string) (setq text (substring text 0 5)))
      (should (equal "xxxlo" (car (foreign-call '(nil . "memset") :string (vector type :int :size) text ?x 3))))
      (should (string-prefix-p "hello" text)))))

(ert-deftest romacs-foreign-returns-a-struct ()
  (should (equal '(3 2) (romacs-foreign-tests--div 17 5))))

(ert-deftest romacs-foreign-calls-a-variadic-function ()
  (with-foreign-memory ((buffer 64))
    (foreign-call '(nil . "snprintf") :int [:pointer :size :string &rest :int :double] buffer 64 "%d %.1f" 42 2.5)
    (should (equal "42 2.5" (foreign-read-bytes buffer 6)))))

(ert-deftest romacs-foreign-memory-round-trips ()
  (with-foreign-memory ((place (foreign-size '(:struct :int8 :double :pointer))))
    (should (= 24 (foreign-size '(:struct :int8 :double :pointer))))
    (foreign-write place '(:struct :int8 :double :pointer) '(-3 1.5 nil))
    (should (equal '(-3 1.5 nil) (foreign-read place '(:struct :int8 :double :pointer))))
    (should (= 1.5 (foreign-read place :double 8)))
    (foreign-write-bytes place "abc")
    (should (equal "abc" (foreign-read-bytes place 3)))))

(ert-deftest romacs-foreign-memory-takes-no-string ()
  "A string's copy ends with the write, so its address is never stored."
  (with-foreign-memory ((place (foreign-size '(:struct :int (:struct :string :bytes)))))
    (let ((type '(:struct :int (:struct :string :bytes))))
      (dolist (strings '(("abc" nil) (nil "abc") (nil "")))
        (should-error (foreign-write place type (list 7 strings)))
        (should (equal '(0 (nil nil)) (foreign-read place type))))
      (should-error (foreign-write place :string "abc"))
      ;; An address is the caller's to keep alive.
      (with-foreign-memory ((text 4))
        (foreign-write-bytes text "abc")
        (foreign-write place type (list 7 (list text nil)))
        (should (equal '(7 ("abc" nil)) (foreign-read place type)))
        (foreign-write place :string text)
        (should (equal "abc" (foreign-read place :string)))
        (foreign-write place :string nil)
        (should-not (foreign-read place :string))))))

(ert-deftest romacs-foreign-refuses-endless-types-and-values ()
  (let ((type (list :struct nil)) (value (list nil)) (vector (vector nil)))
    (setcar (cdr type) type)
    (setcar value value)
    (aset vector 0 vector)
    (should-error (foreign-size type))
    (should-error (foreign-call '(nil . "abs") type [:int] 1))
    (should-error (foreign-call '(nil . "abs") :int (list type) 1))
    (dolist (endless (list value vector))
      (should-error (foreign-call '(nil . "abs") :int [:int] endless))
      (should-error (foreign-read endless :int))))
  ;; A list without an end, in each place one is read.
  (let ((spine (list :int)))
    (setcdr spine spine)
    (dolist (read (list (lambda () (foreign-size (cons :struct spine)))
                        (lambda () (foreign-call '(nil . "abs") :int spine 1))
                        (lambda () (foreign-call '(nil . "abs") :int [:int] spine))
                        (lambda () (foreign-call (cons spine "abs") :int [:int] 1))))
      (should (string-search "circular, too deep or too large"
                             (error-message-string (should-error (funcall read)))))))
  ;; Forty levels, each twice the one below: few conses, 2^40 items.
  (let ((type :int) (value 1))
    (dotimes (_ 40) (setq type (list :struct type type) value (list value value)))
    (should-error (foreign-size type))
    (should-error (foreign-call '(nil . "abs") :int [:int] value))))

(ert-deftest romacs-foreign-reads-deep-and-long-structs ()
  (let ((type :int))
    (dotimes (_ 60) (setq type (list :struct type)))
    (should (= 4 (foreign-size type))))
  (should (= 400000 (foreign-size (cons :struct (make-list 100000 :int))))))

(ert-deftest romacs-foreign-gives-errno ()
  (pcase-let ((`(,result . ,errno) (foreign-call '(nil . "close") :int [:int] -1)))
    (should (= -1 result))
    (should (= 9 errno))))

(ert-deftest romacs-foreign-refuses-what-c-cannot-hold ()
  (should-error (romacs-foreign-tests--abs "text"))
  (should-error (romacs-foreign-tests--abs (expt 2 40)))
  (should-error (foreign-call '(nil . "no_such_function_anywhere") :int []))
  (should-error (foreign-call '(nil . "abs") :no-such-type [:int] 1))
  (should-error (foreign-read nil :int)))

(ert-deftest romacs-foreign-memory-is-freed-when-its-body-ends-early ()
  (should (eq 'out (catch 'out (with-foreign-memory ((_place :int)) (throw 'out 'out))))))

;;; romacs-foreign-tests.el ends here
