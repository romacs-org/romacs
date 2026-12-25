;;; romacs-agent-log-fit-tests.el --- What a chat cuts to its windows' width -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>
(require 'ert)
(require 'cl-lib)
(require 'romacs-mcp)

(let ((romacs-mcp-call-function romacs-mcp-call-function)
      (romacs-mcp-tools (copy-alist romacs-mcp-tools)))
  (require 'romacs-agent)
  (require 'romacs-agent-log))

(defmacro romacs-agent-log-fit-tests--with (columns &rest body)
  "BODY in a chat whose windows leave COLUMNS (a variable `width' BODY may
set), `draw' drawing an event and `seen' giving the transcript's lines as
they show."
  (declare (indent 1))
  `(let ((width ,columns)
         (session (romacs-agent--make :id "F" :harness 'claude :state 'running
                                      :tools (make-hash-table :test #'equal)
                                      :streamed (make-hash-table :test #'equal))))
     (with-temp-buffer
       (romacs-agent-log-mode)
       (setq romacs-agent-log--session session
             romacs-agent-log--end (point-min-marker)
             romacs-agent-log--input (point-min-marker))
       (set-marker-insertion-type romacs-agent-log--end t)
       (cl-letf (((symbol-function 'romacs-agent-log-fit--window-width) (lambda () width)))
         (save-window-excursion
           (set-window-buffer (selected-window) (current-buffer))
           (cl-flet ((draw (&rest event) (romacs-agent-log-draw session event))
                     (seen () (romacs-agent-log-fit-tests--seen)))
             (ignore #'draw #'seen)
             ,@body))))))

(defun romacs-agent-log-fit-tests--seen ()
  "The lines of the current chat's transcript as they show."
  (let ((at (point-min)) (text ""))
    (while (< at romacs-agent-log--end)
      (let ((next (min romacs-agent-log--end (next-char-property-change at)))
            (hidden (invisible-p at)) (shown (get-text-property at 'display)))
        (setq text (concat text (cond (hidden (if (or (eq hidden t) (string-suffix-p "…" text)) "" "…"))
                                      ((stringp shown) shown)
                                      (t (buffer-substring-no-properties at next))))
              at next)))
    (split-string text "\n" t)))

(defun romacs-agent-log-fit-tests--input (command)
  (let ((input (make-hash-table :test #'equal)))
    (puthash "command" command input)
    input))

(defun romacs-agent-log-fit-tests--calls (draw)
  "Have DRAW draw a long command, one inside a subagent, and a failed one."
  (funcall draw :type 'tool :state 'started :name "Bash" :id "a"
           :input (romacs-agent-log-fit-tests--input (concat "cat " (make-string 600 ?界))))
  (funcall draw :type 'tool :state 'completed :output "one\ntwo" :id "a")
  (funcall draw :type 'tool :state 'started :name "Agent" :id "p")
  (funcall draw :type 'tool :state 'started :name "Bash" :parent "p" :id "b"
           :input (romacs-agent-log-fit-tests--input (concat "cat " (make-string 80 ?a))))
  (funcall draw :type 'tool :state 'completed :id "b" :parent "p" :output "ok")
  (funcall draw :type 'tool :state 'started :name "Bash" :id "c"
           :input (romacs-agent-log-fit-tests--input (concat "ls " (make-string 90 ?b))))
  (funcall draw :type 'tool :state 'failed :id "c" :output "no"))

;; Defect: a row drawn before its window's width was known, or for a wider
;; one, wrapped and left its outcome alone on the next line.
(ert-deftest romacs-agent-log-fit-a-tool-row-is-one-line-at-any-width ()
  (romacs-agent-log-fit-tests--with 42
    (romacs-agent-log-fit-tests--calls #'draw)
    (cl-flet ((rows () (cl-remove-if-not (lambda (line) (string-match-p "cat\\|ls b" line)) (seen))))
      (let ((drawn (rows)) (whole (buffer-substring-no-properties (point-min) romacs-agent-log--end)))
        (should (= (length drawn) 3))
        (should (string-suffix-p "… · 2 lines" (nth 0 drawn)))
        (should (string-suffix-p "… · ok" (nth 1 drawn)))
        (dolist (columns '(30 200 42))
          (setq width columns)
          (romacs-agent-log-fit)
          (should (< (- columns 4) (string-width (car (rows)))))
          (dolist (row (rows)) (should (< (string-width row) columns))))
        (should (equal (rows) drawn))
        ;; All of it is there to search and to open.
        (should (equal (buffer-substring-no-properties (point-min) romacs-agent-log--end) whole))
        (should (string-search (make-string 80 ?a) whole))))))

;; Defect: an item pasted in another buffer still hung there.
(ert-deftest romacs-agent-log-an-item-is-copied-without-its-hang ()
  (romacs-agent-log-fit-tests--with 50
    (draw :type 'delta :text "- An item to copy.\n\nWords.")
    (draw :type 'message-end)
    (goto-char (point-min))
    (search-forward "An item")
    (should (equal (get-text-property (point) 'wrap-prefix) "  "))
    (let ((copied (filter-buffer-substring (pos-bol) (pos-eol))))
      (should (equal copied "- An item to copy."))
      (should-not (text-property-not-all 0 (length copied) 'wrap-prefix nil copied)))))

(ert-deftest romacs-agent-log-fit-what-is-paged-in-is-cut-as-what-was-live ()
  (romacs-agent-log-fit-tests--with 50
    (cl-flet ((all ()
                (romacs-agent-log-fit-tests--calls #'draw)
                (draw :type 'thinking :text (string-join (make-list 40 "word") " "))
                (draw :type 'message-end)))
      (all)
      (let ((live (seen)))
        (romacs-agent-log--writing (delete-region (point-min) romacs-agent-log--end))
        (romacs-agent-log--draw-above session nil #'all)
        (should (equal (seen) live))))))

;; Defect: a plan's steps were cut once, to the width they were drawn at.
(ert-deftest romacs-agent-log-fit-a-plan-s-steps-follow-the-width ()
  (romacs-agent-log-fit-tests--with 40
    (draw :type 'steps :steps `((:text ,(make-string 60 ?a) :status "doing") (:text ,(make-string 60 ?b) :status "todo")))
    (cl-flet ((widths () (mapcar #'string-width (cdr (seen)))))
      (should (equal (widths) '(39 39)))
      (setq width 80)
      (romacs-agent-log-fit)
      (should (equal (widths) '(64 64)))
      (setq width 40)
      (draw :type 'steps :steps `((:text ,(make-string 60 ?a) :status "done") (:text ,(make-string 60 ?b) :status "doing")))
      (romacs-agent-log-fit)
      (should (equal (widths) '(39 39))))))

(ert-deftest romacs-agent-log-fit-a-thought-is-cut-to-the-width ()
  (let ((thought "Reading how a reflink, a snapshot, and a copy differ on this file system. Then more."))
    (romacs-agent-log-fit-tests--with 27
      (draw :type 'thinking :text (substring thought 0 50))
      (draw :type 'thinking :text (substring thought 50))
      (draw :type 'thinking :text "\n\nA second paragraph.")
      (draw :type 'message-end)
      (should (string-suffix-p " a reflink…" (car (seen))))
      (setq width 80)
      (romacs-agent-log-fit)
      (should (string-suffix-p " on this file system…" (car (seen))))
      ;; One opened stays open at another width.
      (goto-char (point-min))
      (romacs-agent-log-open)
      (setq width 27)
      (romacs-agent-log-fit)
      (should (= (length (seen)) 2))
      (romacs-agent-log-open)
      (should (equal (length (seen)) 1))
      (should (string-suffix-p " a reflink…" (car (seen)))))))

;; Defect: four options had to change together for a wider page.
(ert-deftest romacs-agent-log-fit-one-option-widens-the-page ()
  (let ((old romacs-agent-log-width))
    (romacs-agent-log-fit-tests--with 100
      (cl-letf (((symbol-function 'romacs-agent-log-fit--window-width) (lambda () romacs-measure)))
        (unwind-protect
            (progn
              (romacs-agent-log-fit-tests--calls #'draw)
              (draw :type 'thinking :text (string-join (make-list 40 "word") " "))
              (draw :type 'message-end)
              (dolist (columns '(100 60))
                (setopt romacs-agent-log-width columns)
                (should (= romacs-measure columns))
                (let ((widths (mapcar #'string-width (seen))))
                  (should (< (- columns 6) (nth 0 widths) columns))
                  (should (< (- columns 6) (car (last widths)) columns)))
                (should (= (string-width (romacs-agent-log--live-line (make-string 300 ?x))) (- columns 6)))))
          (setopt romacs-agent-log-width old))))))

;; Defect: at some window heights the composer cut the page's last line in half.
(ert-deftest romacs-agent-log-fit-a-floating-page-ends-in-the-rows-its-composer-covers ()
  (romacs-agent-log-fit-tests--with 80
    (setq romacs-agent-log--floating t)
    (cl-letf (((symbol-function 'romacs-agent-composer-refresh-header) #'ignore))
      (dolist (waiting (list "" "a message that waits\n"))
        (let ((romacs-agent-log-separator-rows-function (lambda () waiting)))
          (romacs-agent-log--separator t))
        (goto-char (point-max))
        ;; Its keys, its text and its two rims, of three rows' height.
        (dotimes (_ (1+ romacs-agent-composer-min-lines))
          (should (looking-at-p "$"))
          (should (bolp))
          (forward-line -1))
        (should (looking-at-p "$"))))))

(provide 'romacs-agent-log-fit-tests)
;;; romacs-agent-log-fit-tests.el ends here
