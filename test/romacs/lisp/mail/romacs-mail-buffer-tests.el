;;; romacs-mail-buffer-tests.el --- One buffer for each mail, told apart  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-mail-desktop-test-support))
(require 'romacs-mail-bridge)
(require 'romacs-mail-buffer)
(require 'romacs-mail-link)
(require 'romacs-agent-complete-paths)

(defun romacs-mail-buffer-tests--open (id)
  "Open message ID from the selected tree as RET does and return its buffer."
  (romacs-mail-tree--goto id)
  (romacs-mail-point-seen)
  (romacs-mail-tree-show-message)
  (let ((buffer (window-buffer)))
    (should (romacs-mail-tests--wait (lambda () (buffer-local-value 'romacs-mail-show--messages buffer))))
    buffer))

(defun romacs-mail-buffer-tests--viewers ()
  "The buffers that show one mail."
  (seq-filter (lambda (b) (with-current-buffer b (romacs-mail-buffer--one))) (buffer-list)))

(ert-deftest romacs-mail-buffer-a-thread-opened-again-keeps-its-message-buffer ()
  "After a restart, or its tree killed, RET shows any message where the last was."
  (romacs-mail-desktop-tests--with
    (let* ((viewer (romacs-mail-desktop-tests--viewer))
           (tree (buffer-local-value 'romacs-mail-show--tree viewer))
           (viewer (romacs-mail-desktop-tests--restart viewer)))
      (kill-buffer tree)
      (romacs-mail-desktop-tests--tree)
      (should (eq (romacs-mail-buffer-tests--open "m3@example.org") viewer))
      (kill-buffer (buffer-local-value 'romacs-mail-show--tree viewer))
      (romacs-mail-desktop-tests--away)
      (romacs-mail-desktop-tests--tree)
      (should (eq (romacs-mail-buffer-tests--open "m1@example.org") viewer))
      (should (equal (romacs-mail-buffer-tests--viewers) (list viewer))))))

(ert-deftest romacs-mail-buffer-another-window-keeps-its-message ()
  "RET in a tree takes no message buffer from a window that shows it."
  (romacs-mail-desktop-tests--with
    (let ((viewer (romacs-mail-desktop-tests--viewer)))
      (kill-buffer (buffer-local-value 'romacs-mail-show--tree viewer))
      (set-window-buffer (selected-window) viewer)
      (select-window (split-window-right))
      (romacs-mail-desktop-tests--tree)
      (should-not (eq (romacs-mail-buffer-tests--open "m3@example.org") viewer))
      (should (equal (buffer-local-value 'romacs-mail-show--message-id viewer) "m1@example.org")))))

(ert-deftest romacs-mail-buffer-replies-of-one-subject-have-names-of-their-own ()
  (cl-flet ((title (from date &optional sender)
              (romacs-mail-buffer-title
               (romacs-rpc-object "subject" "Re: How precisely to reject nonfree software here" "from" from "date" date)
               sender)))
    (let ((ann (title "Ann <a@example.org>" 1764900000 t)))
      (should (string-prefix-p "Ann · " ann))
      (should (string-search "How precisely" ann))
      (should-not (equal ann (title "Bob <b@example.org>" 1764900000 t)))
      (should-not (equal ann (title "Ann <a@example.org>" 1764903600 t)))
      (should (string-prefix-p "b@example.org · " (title "<b@example.org>" 1764900000 t)))
      (should-not (equal (title "CI" 1764900000) (title "CI" 1764903600))))))

(ert-deftest romacs-mail-buffer-given-to-an-agent-names-its-mail ()
  "A draft's `@' cites the mail itself, read already or only restored, and
opening that link goes to the buffer there is."
  (romacs-mail-desktop-tests--with
    (let* ((stamp "~0123456789abcdef0123456789abcdef") (name (concat "m1@example.org" stamp)))
      (dolist (mail (append romacs-mail-desktop-tests--messages romacs-mail-desktop-tests--rows nil))
        (puthash "mail" (concat (gethash "mail" mail) stamp) mail))
      (romacs-mail-desktop-tests--tree)
      (let ((viewer (romacs-mail-buffer-tests--open name)))
        (cl-flet ((given (buffer) (with-temp-buffer (funcall (romacs-agent-complete-paths--reference buffer ""))))
                  (cited (buffer) (format "Romacs buffer %S (%s)" (buffer-name buffer) (romacs-mail-link name))))
          (should (equal (given viewer) (cited viewer)))
          (let ((restored (romacs-mail-desktop-tests--restart viewer)))
            (should (equal (given restored) (cited restored)))
            (romacs-mail-link-open (romacs-link-path "mail" (romacs-mail-link name)))
            (should (eq (window-buffer) restored))))))))

(ert-deftest romacs-mail-buffer-found-again-opens-the-mail ()
  "A mail left folded and unread, as an agent leaves one, is opened and read
by its link and by RET, and a link takes no buffer from its tree."
  (dolist (by '(link tree))
    (romacs-mail-desktop-tests--with
      (let* ((stamp "~0123456789abcdef0123456789abcdef") (name (concat "m2@example.org" stamp)))
        (dolist (mail (append romacs-mail-desktop-tests--messages romacs-mail-desktop-tests--rows nil))
          (puthash "mail" (concat (gethash "mail" mail) stamp) mail))
        (let ((left (romacs-mail--new-message-buffer
                     (seq-find (lambda (m) (equal (romacs-mail-name m) name)) romacs-mail-desktop-tests--messages)
                     nil #'always)))
          (should-not (string-search "body of" (with-current-buffer left (buffer-string))))
          (romacs-mail-desktop-tests--tree)
          (if (eq by 'tree) (romacs-mail-buffer-tests--open name)
            (romacs-mail-link-open (romacs-link-path "mail" (romacs-mail-link name))))
          (should (eq (window-buffer) left))
          (should (romacs-mail-tests--wait (lambda () (assoc "tag" fake-requests))))
          (with-current-buffer left
            (should (string-search "body of" (buffer-string)))
            (let ((tree romacs-mail-show--tree))
              (should (eq (and tree t) (eq by 'tree)))
              (romacs-mail-link-open (romacs-link-path "mail" (romacs-mail-link name)))
              (should (eq romacs-mail-show--tree tree)))))))))

;;; romacs-mail-buffer-tests.el ends here
