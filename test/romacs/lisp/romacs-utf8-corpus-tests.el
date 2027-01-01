;;; romacs-utf8-corpus-tests.el --- Legacy input codes in UTF-8 sources -*- lexical-binding: t -*-

(require 'ert)
(require 'ethio-util)
(require 'quail)

(declare-function tit--tsang-quick-converter "titdic-cnv" (dicbuf tsang-p big5-p))

(ert-deftest romacs-utf8-corpus-robin-tex-aliases ()
  (with-temp-buffer
    (let ((tex "\\yWaG\\MWeG\\qqeG\\ornamentG"))
      (insert tex "\\wWeG")
      (robin-convert-buffer "ethiopic-tex")
      (should (equal (buffer-string) (string ?ዯ ?ᎀ ?ⷀ ?፠ #x1A01C5)))
      (goto-char (point-max))
      (insert (string #x1A00EF #x1A0188 #x1A0180 #x1A01C0 #x1A01CC))
      (robin-invert-buffer "ethiopic-tex")
      (should (equal (buffer-string) (concat tex "\\wWeG" tex "\\dotG"))))))

(ert-deftest romacs-utf8-corpus-quail-ethiopic ()
  (unless (quail-package "ethiopic")
    (load "quail/ethiopic"))
  (let ((quail-current-package (quail-package "ethiopic")))
    (should (eq (car (quail-lookup-key "mWe")) ?ᎀ))
    (should (eq (car (quail-lookup-key "gge")) ?ⷘ))
    (should (eq (car (quail-lookup-key "wWe")) #x1A01C5))
    (should (equal (cdar (quail-lookup-key "lWe"))
                   (vector (string ?ል #x1A01C5))))))

(ert-deftest romacs-utf8-corpus-gemination ()
  (with-temp-buffer
    (insert "ላ")
    (ethio-gemination)
    (should (equal (buffer-string) "ላ፟"))
    (let ((text (buffer-substring-no-properties (point-min) (point-max))))
      (should (= (funcall (aref composition-function-table #x135F) 1 nil nil text nil) 2))
      (should (get-text-property 0 'composition text)))))

(defun romacs-utf8-corpus--punctuation (big5)
  "Read the generated Quail punctuation rules for BIG5 or CNS."
  (with-temp-buffer
    (insert "A440 一 A\n")
    (let ((dictionary (current-buffer)))
      (with-temp-buffer
        (tit--tsang-quick-converter dictionary t big5)
        (goto-char (point-min))
        (search-forward "(quail-define-rules")
        (beginning-of-line)
        (let ((rules (cdr (read (current-buffer)))))
          (mapcar (lambda (key) (cadr (assoc key rules))) '("z|" "z~" "z-" "z_")))))))

(ert-deftest romacs-utf8-corpus-dictionary-punctuation ()
  (unless (fboundp 'tit--tsang-quick-converter)
    (load "titdic-cnv"))
  (should (equal (romacs-utf8-corpus--punctuation nil)
                 (list (string ?︱ ?︲ #x114019 ?｜) (string ?∼ ?﹋ ?﹌ #x11401B #x11401C)
                       (string ?— ?– ?‾ #x114061 ?－ ?﹣) (string ?＿ #x114063))))
  (should (equal (romacs-utf8-corpus--punctuation t)
                 '("｜︱︳∣" "～﹋﹌︴﹏" "–—¯￣－﹣" "＿ˍ"))))

;;; romacs-utf8-corpus-tests.el ends here
