;;; romacs-drop.el --- Files another program drops on a pane  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; The host names the pane that files are dragged over or let go on, as the
;; screen showed it (crates/romacs-vm/src/file_drag.rs).
;;
;; Files are let go before they are named: the other program may take its time
;; to say which they are.  Whether they are taken, and by which pane, is
;; settled as they are let go (`romacs-drop-let-go').  Named, they are one
;; event, bound to `romacs-drop-files' like any key.  It gives them to the
;; handlers the pane's buffer has for them in `dnd-protocol-alist', in their
;; order, and visits those it has none for: nothing is browsed, sent, moved or
;; inserted as text.  While a question waits for its answer they are no event,
;; for it would take them as one.
;;
;; Meanwhile a label at the pane's foot says what letting go would do there
;; (`romacs--drag-look').  It asks the very handler that would get the files:
;; a function, its symbol's property `romacs-drop-label', called in the pane's
;; buffer with the files in words.  It returns (ICON DOES [PLACE]), a role of
;; `romacs-icons-roles' and what is done with them, or a string: why nothing.

;;; Code:

(eval-when-compile (require 'subr-x) (require 'cl-lib))
(declare-function dnd--assign "dnd" (urls))
(declare-function dnd--deliver "dnd" (urls action))
(declare-function dnd-open-local-file "dnd" (uri action))
(declare-function romacs-icon-text "romacs-icons-roles" (name))
(declare-function romacs-layer-hide "romacs-layer" (buffer))
(declare-function romacs-layer-notify "romacs-layer" (text &optional kind))
(declare-function romacs-layer-show "romacs-layer" (buffer &rest args))
(declare-function romacs-layer-toast-clear "romacs-layer" ())
(declare-function romacs-layers "romacs-layer" ())
(declare-function romacs-popup--parameters "romacs-popup" (kind face &optional buffer rim))
(declare-function romacs-popup-window-columns "romacs-popup" (kind window))
(declare-function romacs-truncate-middle "romacs-truncate" (name width))
(declare-function url-hexify-string "url-util" (string &optional allowed-chars))

(defvar romacs--drag-files nil
  "The files dragged over a pane the host has `romacs--drag-look' look at.")

;;;; What the files are

(defun romacs-drop--name (path)
  "PATH's last name, or PATH itself where it has none.
No file name handler gets to see it (`romacs-drop--local')."
  (let* ((file-name-handler-alist nil) (name (file-name-nondirectory (directory-file-name path))))
    (if (equal name "") path name)))

(defun romacs-drop--what (names count)
  "COUNT files in words: their number, or the only one's of NAMES."
  (pcase count
    (0 "files")
    (1 (romacs-drop--name (car names)))
    (_ (format "%d files" count))))

(defun romacs-drop-names (paths)
  "The first of PATHS by name, and how many more there are."
  (let ((more (- (length paths) 3)))
    (concat (mapconcat #'romacs-drop--name (take 3 paths) ", ") (if (> more 0) (format " and %d more" more) ""))))

(defconst romacs-drop--as-is
  (let ((mask (make-vector 256 nil)))
    (dolist (range '((?a . ?z) (?A . ?Z) (?0 . ?9) (?- . ?/) (?_ . ?_) (?~ . ?~)) mask)
      (cl-loop for character from (car range) to (cdr range) do (aset mask character t))))
  "The bytes of a name that its URI has as they are, by `url-hexify-string'.")

(defun romacs-drop--uri (path)
  "The file: URI of PATH, as `dnd-get-local-file-name' decodes it."
  (require 'url-util)
  (concat "file://" (url-hexify-string path romacs-drop--as-is)))

(defun romacs-drop--local (path)
  "PATH without its dots, if it is a file or a directory here that can be
read, else nil.  Any program can have made it up: no file name handler gets
to see it, and one that would be a handler's once its dots are gone, remote
or quoted, is not looked at."
  (let* ((handlers file-name-handler-alist) (file-name-handler-alist nil)
         (name (expand-file-name (concat "/" (string-trim-left path "/+")))))
    (and (not (let ((file-name-handler-alist handlers)) (find-file-name-handler name 'file-remote-p)))
         (or (file-regular-p name) (file-directory-p name))
         (file-readable-p name)
         name)))

(defun romacs-drop--sorted-out (paths)
  "PATHS as (GOOD . BAD): the names of the files here, and the others."
  (let (good bad)
    (dolist (path paths (cons (nreverse good) (nreverse bad)))
      (if-let* ((name (romacs-drop--local path))) (push name good) (push path bad)))))

;;;; Let go, then named

(defvar romacs-drop--released nil
  "The drops whose files are yet to be named, the latest first: for each its
number, the pane they were let go on and the buffer that showed there.")

(defun romacs-drop--unready (reading)
  "Why no files can be let go now, wherever they are, or nil.
READING is whether the command loop waits for a command's keys."
  (cond ((active-minibuffer-window) "Answer the minibuffer first, then drop the files again")
        ((not (and reading (equal (this-single-command-keys) [])))
         "A command waits for a key: finish it, then drop the files again")))

(defconst romacs-drop--changed "The pane changed before the files came: drop them again"
  "Why files are for no pane after the one they were let go on changed.")

(defun romacs-drop--shows-p (pane buffer)
  "Whether PANE is live and shows BUFFER."
  (and (window-live-p pane) (eq (window-buffer pane) buffer)))

(defun romacs-drop-let-go (drop reading)
  "Await the files of DROP, (NUMBER PANE), or tell the user why not.
PANE is nil where none was, and `changed' where another came since.  READING
is whether the command loop waits for a command's keys."
  ;; Whatever comes of them, they are over no pane any more.
  (romacs-drop--hide)
  (pcase-let ((`(,number ,pane) drop))
    (if-let* ((why (or (romacs-drop--unready reading)
                       (pcase pane ('nil "Drop files on a pane") ('changed romacs-drop--changed)))))
        (romacs-drop-tell why)
      ;; One whose names were lost with other input is awaited no longer.
      (setq romacs-drop--released (take 8 (cons (list number pane (window-buffer pane)) romacs-drop--released)))))
  nil)

(defun romacs-drop-named (drop time reading)
  "The event of DROP, (NUMBER PATHS REFUSED), let go at TIME, or nil.
Then none is awaited by that number, or the user was told why, and all is as
it was.  READING is as `romacs-drop-let-go' has it."
  (pcase-let* ((`(,number ,paths ,refused) drop) (released (assq number romacs-drop--released))
               (`(,_ ,pane ,buffer) released))
    (setq romacs-drop--released (remq released romacs-drop--released))
    (when released
      (if-let* ((why (cond ((romacs-drop--unready reading))
                           ((not (or paths refused)) "The files never came: drop them again")
                           ((not (romacs-drop--shows-p pane buffer)) romacs-drop--changed))))
          (ignore (romacs-drop-tell why))
        `(romacs-drop-files (,pane nil (0 . 0) ,time) ,buffer ,paths ,refused)))))

(defun romacs-drop-tell (why)
  "Tell the user WHY files were not taken, beside a prompt that shows."
  (let ((inhibit-message (fboundp 'romacs-layer-notify))) (message "%s" why))
  (when (fboundp 'romacs-layer-notify) (romacs-layer-notify why 'error)))

(defun romacs-drop--give (paths)
  "Give PATHS to the current buffer's handlers of them, and visit any left."
  (require 'dnd)
  (dolist (uri (cdr (dnd--deliver (mapcar #'romacs-drop--uri paths) 'copy)))
    (dnd-open-local-file uri 'copy)))

(defun romacs-drop-files (event)
  "Take the files another program let go on a pane, as EVENT tells.
What the pane's buffer does with files is its own: a chat attaches them,
Dired copies them to its directory.  Any other visits them, in order."
  (interactive "e")
  (pcase-let* ((`(,_ (,window . ,_) ,buffer ,paths ,refused) event)
               (`(,good . ,bad) (romacs-drop--sorted-out paths)) (bad (append bad refused)))
    ;; Something may have run between the event and its command.
    (unless (romacs-drop--shows-p window buffer) (user-error "%s" romacs-drop--changed))
    (when good
      (select-window window)
      (romacs-drop--give good))
    (when bad
      (romacs-drop-tell (concat "Not a file on this computer that can be read: " (romacs-drop-names bad))))))

(define-key global-map [romacs-drop-files] #'romacs-drop-files)

;;;; What letting go would do

(put 'dnd-open-local-file 'romacs-drop-label (lambda (what) (list 'default (concat "Open " what))))

(defun romacs-drop--label (names count)
  "What letting COUNT files go on the current buffer does, as a handler's
`romacs-drop-label' says it.  NAMES are the first of them."
  (require 'dnd)
  (pcase-let* ((`(,handler . ,taken) (car (dnd--assign (mapcar #'romacs-drop--uri (or names '("/"))))))
               (handler (if taken handler 'dnd-open-local-file))
               (label (and (symbolp handler) (get handler 'romacs-drop-label)))
               (what (romacs-drop--what names count)))
    (if label (funcall label what) (list 'default (concat "Give " what) (buffer-name)))))

(defun romacs-drop--says (pane names count refused)
  "What the label at PANE says of COUNT files, the first of them NAMES, and of
as many as REFUSED that are none here: as `romacs-drop--label' returns it."
  (cond ((active-minibuffer-window) "Answer the minibuffer first")
        ((and (= count 0) (> refused 0)) "Only files on this computer can be dropped")
        (t (with-current-buffer (window-buffer pane) (romacs-drop--label names count)))))

(defun romacs-drop--text (says columns)
  "SAYS, as `romacs-drop--says' returns it, in at most COLUMNS."
  (pcase-let* ((`(,role ,does ,place) (if (stringp says) (list 'missing says) says))
               (icon (if-let* ((text (romacs-icon-text role))) (concat text " ") ""))
               (to (if place " to " "")) (room (- columns (string-width icon) (string-width to)))
               (place (if place (romacs-truncate-middle place (max 1 (/ room 2) (- room (string-width does)))) ""))
               (does (romacs-truncate-middle does (max 1 (- room (string-width place))))))
    (concat (propertize icon 'face (if (stringp says) 'romacs-layer-toast-error '((:weight normal) romacs-input-mark-text)))
            (propertize does 'face 'romacs-input-header)
            (propertize to 'face 'romacs-input-hint) (propertize place 'face 'romacs-input-mark-text))))

(defconst romacs-drop--buffer " *romacs-drop*" "The label's buffer.")

(defun romacs-drop--insert (text)
  "The label's buffer, with TEXT its only text."
  (with-current-buffer (get-buffer-create romacs-drop--buffer)
    (setq-local mode-line-format nil header-line-format nil cursor-type nil truncate-lines t buffer-undo-list t)
    (erase-buffer)
    (insert " " text)
    (goto-char (point-min))
    (current-buffer)))

(defun romacs-drop--foot (pane)
  "The pixels the label keeps from PANE's bottom: a margin, or what clears the
composer floating there and the card on top of it."
  (let ((bottom (nth 3 (window-edges pane t nil t))))
    (cl-loop for layer in (romacs-layers)
             when (and (eq (plist-get layer :anchor) pane) (memq (plist-get layer :kind) '(input card)))
             maximize (+ 10 (- bottom (cdr (plist-get layer :position)))) into foot
             finally return (max 12 (or foot 0)))))

(defun romacs-drop--show (pane says)
  "Show what SAYS says (`romacs-drop--says') at PANE's foot.
What lies under the label gets the pointer, and the files let go on it."
  (require 'romacs-input-core)
  ;; What the last command said is over, as before the next one.
  (unless (romacs-drop--shown-p) (romacs-layer-toast-clear))
  (let* ((text (romacs-drop--text says (max 1 (- (romacs-popup-window-columns 'hints pane) 2))))
         (buffer (romacs-drop--insert text)))
    ;; A line keeps its last column for the mark that it is cut off: there is
    ;; one more before the text, so both sides are as wide.
    (romacs-layer-show buffer :position `(window-bottom-center ,pane 12 ,(romacs-drop--foot pane) 12)
                       :columns (+ 2 (/ (string-pixel-width text) (float (frame-char-width (window-frame pane))))) :lines 1
                       :parameters `(,@(romacs-popup--parameters
                                        'hints 'romacs-input-surface nil (if (stringp says) 'romacs-layer-toast-error 'romacs-input-mark-text))
                                     (romacs-layer-pointer-passthrough . t)))))

(defun romacs-drop--shown-p ()
  "Whether the label shows, over whichever frame."
  (get-buffer-window romacs-drop--buffer 'visible))

(defvar romacs-drop--confirmation nil
  "The current confirmation's (TIMER PANE BUFFER), or nil during a drag.")

(defun romacs-drop--check-pane ()
  "End the confirmation if its pane went away or changed buffers."
  (when-let* ((owner romacs-drop--confirmation))
    (unless (romacs-drop--shows-p (nth 1 owner) (nth 2 owner)) (romacs-drop--hide))))

(defun romacs-drop-confirm (pane says)
  "Briefly show SAYS at PANE's foot after a successful drop.
SAYS has the same form as a drag label (see `romacs-drop--says')."
  ;; A slow copy may end after another drag has begun.
  (when romacs-drop--confirmation (romacs-drop--hide))
  (when (and (not (romacs-drop--shown-p)) (romacs-drop--show pane says))
    (let ((owner (list nil pane (window-buffer pane))))
      (setcar owner (run-at-time 1.8 nil (lambda () (when (eq owner romacs-drop--confirmation) (romacs-drop--hide)))))
      (setq romacs-drop--confirmation owner)
      (add-hook 'pre-command-hook #'romacs-drop--hide)
      (add-hook 'window-state-change-hook #'romacs-drop--check-pane))))

(defun romacs-drop--hide ()
  "Hide the label, and return non-nil if it showed."
  (when romacs-drop--confirmation
    (cancel-timer (car romacs-drop--confirmation))
    (setq romacs-drop--confirmation nil)
    (remove-hook 'pre-command-hook #'romacs-drop--hide)
    (remove-hook 'window-state-change-hook #'romacs-drop--check-pane))
  (when (romacs-drop--shown-p)
    (romacs-layer-hide romacs-drop--buffer)
    t))

(defun romacs--drag-look (files)
  "Show what letting FILES go would do, or nothing when it is nil.
They are (PANE NAMES COUNT REFUSED): the first of their names, how many they
are, and how many more are no files here.  PANE is as `romacs-drop-let-go'
has it.  Return non-nil when the screen changed."
  (pcase-let ((`(,pane ,names ,count ,refused) files))
    (cond ((windowp pane)
           (when romacs-drop--confirmation (romacs-drop--hide))
           (romacs-drop--show pane (romacs-drop--says pane names count refused)))
          ((not romacs-drop--confirmation) (romacs-drop--hide)))))

(provide 'romacs-drop)
;;; romacs-drop.el ends here
