;;; romacs-document-boxes-tests.el --- Code's boxes in edited files  -*- lexical-binding: t; -*-

;;; Commentary:
;; A block of code in a Markdown or an Org file stands on one box
;; (`romacs-ui-box-code').  After any edit the boxes are those the same
;; text gets when it is first opened.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-markdown-mode)
(require 'org)
(require 'org-indent)
(require 'org-presentation-blocks)
(require 'romacs-fontify)

(defun romacs-document-boxes-tests--boxes ()
  "Each box of the buffer, as it is drawn: (START END LOOK).
Stretches side by side whose looks have one `:id' are one box."
  (let ((at (point-min)) boxes)
    (while (setq at (text-property-not-all at (point-max) 'romacs-block nil))
      (let ((end (next-single-property-change at 'romacs-block nil (point-max)))
            (look (get-text-property at 'romacs-block)))
        (should (plist-get (cdr look) :id))
        (if (and (eql at (cadar boxes)) (equal look (nth 2 (car boxes))))
            (setf (cadar boxes) end)
          (push (list at end look) boxes))
        (setq at end)))
    (nreverse boxes)))

(defun romacs-document-boxes-tests--check-pads ()
  "Check that code at the left edge stands in from its box, and that alone."
  (let ((boxes (romacs-document-boxes-tests--boxes)))
    (cl-loop for at from (point-min) below (point-max)
             for box = (seq-find (pcase-lambda (`(,beg ,end ,_)) (and (<= beg at) (< at end))) boxes)
             for pad = (and box (save-excursion (goto-char (car box)) (zerop (current-indentation))) '(space :width 2))
             do (ert-info ((format "at %d of %S" at (buffer-string)))
                  (dolist (key '(line-prefix wrap-prefix))
                    (should (equal pad (get-text-property at key))))))))

(defun romacs-document-boxes-tests--texts ()
  "What each box of the buffer holds."
  (mapcar (pcase-lambda (`(,beg ,end ,_)) (buffer-substring-no-properties beg end))
          (romacs-document-boxes-tests--boxes)))

(defun romacs-document-boxes-tests--open (mode text)
  "A buffer of TEXT in MODE, fontified: its caller's to kill.
Font Lock is on, as in a session: what is edited is fontified again, and
no more than that."
  (with-current-buffer (generate-new-buffer "document-boxes")
    (insert text)
    (funcall mode)
    (buffer-enable-undo)
    (let ((noninteractive nil)) (font-lock-mode 1))
    (should (bound-and-true-p jit-lock-mode))
    (font-lock-ensure)
    (current-buffer)))

(defmacro romacs-document-boxes-tests--with (mode text &rest body)
  "BODY in a fontified buffer of TEXT in MODE, point at its start."
  (declare (indent 2))
  `(let ((buffer (romacs-document-boxes-tests--open ,mode ,text)))
     (unwind-protect (with-current-buffer buffer (goto-char (point-min)) ,@body)
       (kill-buffer buffer))))

(defun romacs-document-boxes-tests--check ()
  "Check the buffer's boxes against those of its text opened afresh."
  (font-lock-ensure)
  (romacs-document-boxes-tests--check-pads)
  (let ((fresh (romacs-document-boxes-tests--open major-mode (buffer-substring-no-properties (point-min) (point-max)))))
    (unwind-protect
        (should (equal (romacs-document-boxes-tests--boxes)
                       (with-current-buffer fresh (romacs-document-boxes-tests--boxes))))
      (kill-buffer fresh))))

(defun romacs-document-boxes-tests--edit (needle edit)
  "Do EDIT after the first NEEDLE, then undo it: right after each."
  (let ((before (romacs-document-boxes-tests--texts)))
    (goto-char (point-min))
    (search-forward needle)
    (undo-boundary)
    (funcall edit)
    (romacs-document-boxes-tests--check)
    (undo-boundary)
    (let ((last-command nil)) (undo))
    (romacs-document-boxes-tests--check)
    (should (equal before (romacs-document-boxes-tests--texts)))))

(defun romacs-document-boxes-tests--edits (fence close)
  "Make each kind of edit about a code block opened by FENCE and closed by
CLOSE, whose first line is \"one\"."
  (pcase-dolist (`(,needle . ,edit)
                 `(("one" . ,(lambda () (insert-and-inherit "x")))
                   ("one" . ,(lambda () (insert-and-inherit "\n\nx")))
                   ("one" . ,(lambda () (insert "\n" close "\n\nBetween.\n\n" fence)))
                   ("one" . ,(lambda () (insert "\n" close "\n" fence)))
                   ("one" . ,(lambda () (delete-region (pos-bol) (1+ (pos-eol)))))
                   (,fence . ,(lambda () (delete-region (pos-bol) (1+ (pos-eol)))))
                   (,fence . ,(lambda () (delete-char -3)))
                   (,(concat "two\n" close) . ,(lambda () (delete-region (pos-bol) (1+ (pos-eol)))))
                   (,(concat "two\n" close) . ,(lambda () (insert-and-inherit "\nAfter.")))
                   ("Top.\n" . ,(lambda () (insert fence "\n")))
                   ("Top.\n" . ,(lambda () (insert fence "\nnew\n" close "\n")))
                   ("Top." . ,(lambda () (kill-region (point-min) (point-max))))))
    (ert-info ((format "after %S: %S" needle edit)) (romacs-document-boxes-tests--edit needle edit))))

(defconst romacs-document-boxes-tests--markdown
  "Top.\n\n```sh\none\n\ntwo\n```\n\nText.\n\n- item\n\n  ```\n  in\n  ```\n\nEnd.\n\n    indented\n\n---\n\nLast.\n")

(defconst romacs-document-boxes-tests--org
  "Top.\n\n#+begin_example\none\n\ntwo\n#+end_example\n\n- item\n  #+begin_src sh\n  in\n  #+end_src\n* Next\nEnd.\n")

(ert-deftest romacs-document-boxes-markdown-stands-code-on-one-box ()
  (romacs-document-boxes-tests--with #'romacs-markdown-mode romacs-document-boxes-tests--markdown
    (should (equal (romacs-document-boxes-tests--texts)
                   '("```sh\none\n\ntwo\n```" "  ```\n  in\n  ```" "    indented")))
    (romacs-document-boxes-tests--check-pads)))

(ert-deftest romacs-document-boxes-pad-comes-and-goes-with-the-left-edge ()
  "Code indented by its lines or a prefix has no pad beside that, and what
takes a box off leaves a prefix that is not the box's."
  (with-temp-buffer
    (insert "one\n  two\n")
    (cl-flet ((prefixes () (list (get-text-property 1 'line-prefix) (get-text-property 6 'wrap-prefix)))
              (box (left) (romacs-ui-box-code 1 (1- (point-max)) left)))
      (box 0)
      (should (equal (prefixes) '((space :width 2) (space :width 2))))
      ;; One line's pad is lost, the box is not.
      (remove-text-properties 5 7 '(line-prefix nil wrap-prefix nil))
      (box 0)
      (should (equal (prefixes) '((space :width 2) (space :width 2))))
      (box 2)
      (should (equal (prefixes) '(nil nil)))
      (add-text-properties 1 (point-max) '(line-prefix "  " wrap-prefix "  "))
      (box 0)
      (should (equal (prefixes) '("  " "  ")))
      (romacs-ui-unbox-code 1 (point-max))
      (should (equal (prefixes) '("  " "  ")))
      (should-not (romacs-document-boxes-tests--boxes)))))

(ert-deftest romacs-document-boxes-markdown-box-goes-with-its-fence ()
  (dolist (mode '(romacs-markdown-mode romacs-markdown-view-mode))
    (romacs-document-boxes-tests--with mode "Top.\n\n```sh\none\n```\n"
      (should (equal (romacs-document-boxes-tests--texts) '("```sh\none\n```")))
      (let ((inhibit-read-only t))
        (search-forward "```sh\n")
        (delete-region (match-beginning 0) (point))
        (search-forward "```")
        (delete-region (match-beginning 0) (point)))
      (font-lock-ensure)
      (should-not (romacs-document-boxes-tests--boxes))
      (romacs-document-boxes-tests--check-pads))
    (romacs-document-boxes-tests--with mode "```sh\none\n```\n"
      (font-lock-unfontify-buffer)
      (should-not (romacs-document-boxes-tests--boxes))
      (romacs-document-boxes-tests--check-pads))))

(ert-deftest romacs-document-boxes-markdown-reads-an-open-fence-once ()
  "A fence left open at the top of a file is not read a second time."
  (romacs-document-boxes-tests--with #'romacs-markdown-mode "````\none\n\n```\ntwo\n"
    (should (equal (romacs-document-boxes-tests--texts) '("````\none\n\n```\ntwo")))
    (cl-letf (((symbol-function 'romacs-markdown--blocks) (lambda (&rest _) (error "Read again"))))
      (search-forward "one")
      (insert-and-inherit "x")
      (font-lock-ensure))
    (should (equal (romacs-document-boxes-tests--texts) '("````\nonex\n\n```\ntwo")))))

(ert-deftest romacs-document-boxes-markdown-follows-edits ()
  (romacs-document-boxes-tests--with #'romacs-markdown-mode romacs-document-boxes-tests--markdown
    (romacs-document-boxes-tests--edits "```sh" "```")))

(ert-deftest romacs-document-boxes-org-follows-edits ()
  (dolist (shown '(nil t))
    (romacs-document-boxes-tests--with
        (lambda () (org-mode) (setq-local org-presentation shown) (org-display-refresh))
        romacs-document-boxes-tests--org
      (setq-local org-presentation shown)
      (cl-letf* ((open (symbol-function 'romacs-document-boxes-tests--open))
                 ((symbol-function 'romacs-document-boxes-tests--open)
                  (lambda (_ text)
                    (funcall open (lambda () (org-mode) (setq-local org-presentation shown) (org-display-refresh)) text))))
        (romacs-document-boxes-tests--edits "#+begin_example" "#+end_example")))))

(ert-deftest romacs-document-boxes-markdown-rules-are-no-front-matter ()
  "A block after a thematic break has its box however it is first read."
  (romacs-document-boxes-tests--with #'romacs-markdown-mode "Top.\n\n---\ntext\n\n```\nx\n```\n\n---\nEnd.\n"
    (font-lock-unfontify-buffer)
    (should-not (romacs-document-boxes-tests--boxes))
    (search-forward "---")
    (font-lock-fontify-region (pos-bol) (point-max))
    (should (equal (romacs-document-boxes-tests--texts) '("```\nx\n```")))))

(ert-deftest romacs-document-boxes-one-key-keeps-the-box ()
  "A key typed in a block leaves the very box there."
  (romacs-document-boxes-tests--with #'romacs-markdown-mode romacs-document-boxes-tests--markdown
    (search-forward "one")
    (let ((box (get-text-property (1- (point)) 'romacs-block)))
      (insert-and-inherit "x")
      (font-lock-ensure)
      (should (eq box (get-text-property (1- (point)) 'romacs-block)))
      (should (= (length (romacs-document-boxes-tests--boxes)) 3)))))

(ert-deftest romacs-document-boxes-a-yank-carries-none ()
  (dolist (case `((romacs-markdown-mode . ,romacs-document-boxes-tests--markdown)
                  (org-mode . ,romacs-document-boxes-tests--org)))
    (let ((kill-ring nil) (interprogram-cut-function nil) (interprogram-paste-function nil))
      (romacs-document-boxes-tests--with (car case) (cdr case)
        (should (romacs-document-boxes-tests--boxes))
        (kill-ring-save (point-min) (point-max)))
      (with-temp-buffer
        (yank)
        (should (equal (buffer-string) (cdr case)))
        (should-not (romacs-document-boxes-tests--boxes))
        (romacs-document-boxes-tests--check-pads)))))

(ert-deftest romacs-document-boxes-a-yank-takes-the-prefixes-it-lands-in ()
  "What is copied off a box, a card's or code's, stands where `org-indent-mode'
puts the lines it is yanked in; what is in the kill ring keeps its looks."
  (dolist (copied (list (romacs-ui-bubble "one\ntwo" :look 'warning)
                        (with-temp-buffer (insert "one\ntwo") (romacs-ui-box-code 1 8 0) (buffer-string))))
    (let ((kill-ring (list copied)) (interprogram-paste-function nil))
      (romacs-document-boxes-tests--with #'org-mode "* One\n** Two\nbody\n"
        (let ((noninteractive nil)) (org-indent-mode 1))
        (org-indent-indent-buffer)
        (dolist (place '("bo" "Two\n"))
          (goto-char (point-min))
          (search-forward place)
          (yank))
        (goto-char (point-min))
        (forward-line 2)
        (let ((prefix (get-text-property (1- (point-max)) 'line-prefix)))
          (should (stringp prefix))
          (while (not (eobp))
            (should (equal (get-text-property (point) 'line-prefix) prefix))
            (forward-line)))
        (should-not (romacs-document-boxes-tests--boxes))
        (should (get-text-property 0 'romacs-block copied))))))

(ert-deftest romacs-document-boxes-org-leaves-a-block-its-user-s-face ()
  "A block with a face in `org-src-block-faces' has no box, one with no
language by the empty name."
  (defvar org-src-block-faces)
  (let ((org-src-block-faces '(("" success))))
    (dolist (shown '(nil t))
      (romacs-document-boxes-tests--with
          (lambda () (org-mode) (setq-local org-presentation shown) (org-display-refresh))
          "#+begin_src\nx\n#+end_src\n\n#+begin_src sh\ny\n#+end_src\n"
        (should (= 1 (length (romacs-document-boxes-tests--boxes))))))))

(ert-deftest romacs-document-boxes-a-worker-knows-the-buffer-s-own-looks ()
  "A worker whose buffer lacks this one's prefix or block faces is refused."
  (dolist (case '((romacs-markdown-mode line-prefix "| ") (org-mode line-prefix "| ")
                  (org-mode org-src-block-faces (("sh" success)))))
    (with-temp-buffer
      (funcall (car case))
      (require 'org-src)
      (let ((print (romacs-fontify-fingerprint)) (values (romacs-fontify--option-values)))
        (set (make-local-variable (nth 1 case)) (nth 2 case))
        (should-not (equal print (romacs-fontify-fingerprint)))
        (should-not (equal values (romacs-fontify--option-values)))))))

(ert-deftest romacs-document-boxes-org-fold-takes-the-box ()
  "A section folded away hides its block's box whole, the line break that
its heading keeps not in it; a folded block keeps its first line's."
  (dolist (shown '(nil t))
    (romacs-document-boxes-tests--with
        (lambda () (org-mode) (setq-local org-presentation shown) (org-display-refresh))
        "* One\n#+begin_src sh\nx\n#+end_src\n* Two\n#+begin_src sh\ny\n#+end_src\n* Three\n"
      (org-fold-hide-subtree)
      (pcase-let ((`((,beg ,end ,_) (,start ,stop ,_)) (romacs-document-boxes-tests--boxes)))
        (cl-loop for at from beg below end do (should (invisible-p at)))
        (goto-char start)
        (org-fold-hide-block-toggle t)
        (should-not (invisible-p start))
        (should (invisible-p (1- stop)))))))

(ert-deftest romacs-document-boxes-org-stands-where-org-indent-puts-it ()
  (romacs-document-boxes-tests--with #'org-mode "* One\n#+begin_src sh\nx\n#+end_src\n"
    (cl-flet ((left () (or (plist-get (cdr (nth 2 (car (romacs-document-boxes-tests--boxes)))) :left) 0)))
      (should (= (left) 0))
      (let ((noninteractive nil)) (org-indent-mode 1))
      (org-indent-indent-buffer)
      (font-lock-ensure)
      (let ((one (left)))
        (should (= (+ one 2) (string-width (get-text-property (1- (point-max)) 'line-prefix))))
        (goto-char (point-min))
        (insert "**")
        (should (> (left) one))
        (should (= (length (romacs-document-boxes-tests--boxes)) 1))
        (let ((noninteractive nil)) (cl-letf (((symbol-function 'redraw-display) #'ignore)) (org-indent-mode -1)))
        (font-lock-ensure)
        (should (= (left) 0))
        (romacs-document-boxes-tests--check-pads)))))

(ert-deftest romacs-document-boxes-org-indent-keeps-the-pad-above-headings ()
  "`org-indent-mode' marks each line above the first heading with an empty
prefix, and a level's own elsewhere: neither doubles nor drops the pad."
  (romacs-document-boxes-tests--with #'org-mode "#+begin_src sh\nx\n\ny\n#+end_src\n* One\n#+begin_src sh\nz\n#+end_src\n"
    (let ((noninteractive nil)) (org-indent-mode 1))
    (cl-flet ((prefix (needle)
                (goto-char (point-min))
                (search-forward needle)
                (get-text-property (match-beginning 0) 'line-prefix)))
      (dotimes (_ 2)
        (org-indent-indent-buffer)
        (font-lock-ensure)
        (dolist (line '("#+begin" "x" "\ny" "#+end")) (should (equal (prefix line) '(space :width 2))))
        (should (stringp (prefix "z"))))
      ;; A heading above it gives the block a prefix; without it the pad is back.
      (goto-char (point-min))
      (insert "* Top\n")
      (font-lock-ensure)
      (dolist (line '("#+begin" "x" "y" "#+end")) (should (stringp (prefix line))))
      (delete-region (point-min) (progn (goto-char (point-min)) (pos-bol 2)))
      (font-lock-ensure)
      (dolist (line '("#+begin" "x" "\ny" "#+end")) (should (equal (prefix line) '(space :width 2))))
      (let ((noninteractive nil)) (cl-letf (((symbol-function 'redraw-display) #'ignore)) (org-indent-mode -1)))
      (font-lock-ensure)
      (romacs-document-boxes-tests--check-pads))))

(ert-deftest romacs-document-boxes-code-stands-alike-in-every-box ()
  "Indented or not, code starts two columns in from its box, and the box
leaves out a quote's or an item's mark beside it."
  (romacs-document-boxes-tests--with #'romacs-markdown-mode
      "```sh\na\n```\n\nx\n\n1. i\n\n   ```sh\n   b\n   ```\n\n> ```sh\n> c\n> ```\n"
    (should (equal (mapcar (lambda (box) (plist-get (cdr (nth 2 box)) :left)) (romacs-document-boxes-tests--boxes))
                   '(nil 1 2)))))

(ert-deftest romacs-document-boxes-a-worker-ships-them ()
  "Font Lock's worker hands a box over with the faces of its text, and its
text is not left for the session to fontify."
  (let ((shippable (eval romacs-fontify--job-shippable t)))
    (dolist (left '(0 4))
      (should (funcall shippable `(face bold romacs-block ,(romacs-ui-code-box left nil 'code)
                                        line-prefix ,romacs-ui-card--code-pad))))
    (should-not (funcall shippable `(romacs-block ,(romacs-ui-code-box 0) help-echo ,(lambda () "h"))))))

(ert-deftest romacs-document-boxes-a-worker-s-replace-the-old ()
  "What a worker found takes the place of the boxes there and their pads,
and leaves the prefixes `org-indent-mode' gave other lines."
  (with-temp-buffer
    (insert "old\nnew\nheading\n")
    (romacs-ui-box-code 1 4 0)
    (put-text-property 9 17 'line-prefix "*")
    (let ((romacs-fontify--state (make-vector 12 nil))
          (props `(romacs-block ,(romacs-ui-code-box 0 nil 'code)
                                line-prefix (space :width 2) wrap-prefix (space :width 2))))
      (aset romacs-fontify--state 7 1)
      (aset romacs-fontify--state 4 (vector nil))
      (aset romacs-fontify--state 9 0)
      (romacs-fontify--apply 1 (point-max) `((1 ,(vector props) ,(vector 5 8 0) nil (face romacs-block) nil))))
    (should (equal (romacs-document-boxes-tests--texts) '("new")))
    (should-not (get-text-property 1 'line-prefix))
    (should (equal (get-text-property 5 'line-prefix) '(space :width 2)))
    (should (equal (get-text-property 9 'line-prefix) "*"))))

(ert-deftest romacs-document-boxes-org-closer-joins-while-shown ()
  (romacs-document-boxes-tests--with
      (lambda () (org-mode) (setq-local org-presentation t) (org-display-refresh)) romacs-document-boxes-tests--org
    (should (equal (car (romacs-document-boxes-tests--texts)) "#+begin_example\none\n\ntwo\n"))
    (search-forward "#+end_ex")
    (org-presentation-blocks--reveal)
    (should (equal (car (romacs-document-boxes-tests--texts)) "#+begin_example\none\n\ntwo\n#+end_example"))
    (romacs-document-boxes-tests--check-pads)
    (goto-char (point-min))
    (org-presentation-blocks--reveal)
    (romacs-document-boxes-tests--check-pads)
    (should (equal (car (romacs-document-boxes-tests--texts)) "#+begin_example\none\n\ntwo\n"))))

(ert-deftest romacs-document-boxes-org-leaves-the-user-their-look ()
  (romacs-document-boxes-tests--with #'org-mode "#+begin_src sh\nx\n#+end_src\n"
    (should (romacs-document-boxes-tests--boxes))
    (dolist (option '((org-block-faces (t . success)) (org-src-block-faces ("sh" success))))
      (set (make-local-variable (car option)) (cdr option))
      (font-lock-flush)
      (font-lock-ensure)
      (should-not (romacs-document-boxes-tests--boxes))
      (kill-local-variable (car option))))
  (let ((old (face-attribute 'org-block :background)))
    (unwind-protect
        (progn
          (set-face-attribute 'org-block nil :background "red")
          (org-presentation-blocks--derive-surface)
          (should (equal (face-attribute 'org-presentation-blocks-surface :inherit) 'default)))
      (set-face-attribute 'org-block nil :background old)
      (org-presentation-blocks--derive-surface))))

(provide 'romacs-document-boxes-tests)
;;; romacs-document-boxes-tests.el ends here
