;;; hex-view.el --- A file's bytes, in hex and as text  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; `hex-view' lists the bytes of what the current buffer visits, sixteen a
;; row, and `hex-view-file' a file's.  Only the rows near the window are
;; read, so a file of any size opens at once.  Nothing here edits.
;;
;; Bytes come from (file . NAME), a local file, read as it is now, or
;; (bytes . STRING), a unibyte string: a remote file's or an edited
;; buffer's, as they were when asked for.

;;; Code:

(require 'cl-lib)
(require 'hex-util)
(require 'romacs-list-rows)
(require 'romacs-key-hint)
(require 'romacs-desktop-view)

(defconst hex-view--width 16 "The bytes in a row.")
(defconst hex-view--chunk (* 4 1024 1024) "The bytes a search reads at once.")
(defconst hex-view--hex (vconcat (cl-loop for byte below 256 collect (format "%02x" byte)))
  "Each byte's two digits.")
(defconst hex-view--digits 11 "The column a row's first byte is at, after ten digits of offset.")

(defvar-local hex-view--origin nil "Where the bytes come from: (file . NAME) or (bytes . STRING).")
(defvar-local hex-view--search nil
  "The last search, (NEEDLE . OFFSET), OFFSET what it found or nil, until the
bytes are read anew or point is sent elsewhere.  One that waits goes on while
it is this very cons.")
(defvar hex-view--history nil "What was searched for.")

;;;; Bytes

(defun hex-view--state (origin)
  "ORIGIN's (SIZE . CHANGED) now: another when its bytes are."
  (pcase-exhaustive origin
    (`(bytes . ,bytes) (list (length bytes)))
    (`(file . ,name)
     (let ((attributes (or (file-attributes name) (user-error "%s is gone" (abbreviate-file-name name)))))
       (cons (file-attribute-size attributes) (file-attribute-modification-time attributes))))))

(defun hex-view--read (origin from to)
  "ORIGIN's bytes FROM..TO, a unibyte string."
  (pcase-exhaustive origin
    (`(bytes . ,bytes) (substring bytes from to))
    (`(file . ,name)
     (with-temp-buffer
       (set-buffer-multibyte nil)
       (insert-file-contents-literally name nil from to)
       (buffer-string)))))

(defun hex-view--find (origin needle from wait)
  "The offset of the first NEEDLE at or after FROM in ORIGIN, or nil.
WAIT, called between the reads of a large one, says whether to go on."
  (let* ((size (car (hex-view--state origin)))
         (chunk (max hex-view--chunk (* 2 (length needle)))))
    (cl-loop for at from from below size by (- chunk (1- (length needle)))
             for hit = (string-search needle (hex-view--read origin at (min size (+ at chunk))))
             when hit return (+ at hit)
             while (funcall wait))))

;;;; Rows

(defun hex-view--row (n bytes)
  "Row N, which shows BYTES: [N OFFSET HEX TEXT]."
  (vector n (format "%010x" (* n hex-view--width))
          (mapconcat (lambda (byte) (aref hex-view--hex byte)) bytes " ")
          (concat (mapcar (lambda (byte) (if (<= ?\s byte ?~) byte ?.)) bytes))))

(defun hex-view--span (anchor n count)
  "Which of COUNT rows are the N at ANCHOR (romacs-rows.el): (START . END)."
  (pcase-let ((`(,from . ,to)
               (pcase-exhaustive anchor
                 ('first (cons 0 n))
                 ('last (cons (- count n) count))
                 (`(after ,_ . ,key) (cons (1+ key) (+ 1 key n)))
                 (`(before ,_ . ,key) (cons (- key n) key))
                 (`(at ,_ . ,key) (cons key (+ key n))))))
    (let ((start (max 0 (min from count)))) (cons start (max start (min to count))))))

(defun hex-view--page (origin anchor n)
  "ORIGIN's page of N rows at ANCHOR (romacs-rows.el)."
  (pcase-let* ((state (hex-view--state origin))
               (size (car state))
               (count (ceiling size hex-view--width))
               (`(,start . ,end) (hex-view--span anchor n count))
               (bytes (hex-view--read origin (* start hex-view--width) (min size (* end hex-view--width)))))
    (list :rows (cl-loop for row from start below end
                         for at from 0 by hex-view--width
                         collect (hex-view--row row (substring bytes at (min (length bytes) (+ at hex-view--width)))))
          :first start :last (1- end) :less (> start 0) :more (< end count) :stamp state)))

(defun hex-view--source (origin)
  "ORIGIN's bytes as a source of rows."
  (romacs-rows-source (lambda (_view anchor n _land) (hex-view--page origin anchor n))
                      :key (lambda (_row first n) (+ first n))
                      :current (lambda (stamp _read) (equal stamp (hex-view--state origin)))))

;;;; Places

(defun hex-view--offset ()
  "The offset of the byte at point."
  (let* ((column (- (current-column) hex-view--digits))
         (text (* 3 hex-view--width))
         (byte (if (< column text) (/ column 3) (- column text))))
    (+ (* hex-view--width (or (get-text-property (pos-bol) 'romacs-list-id) 0))
       (max 0 (min byte (1- hex-view--width))))))

(defun hex-view--go (offset)
  "Put point on the byte at OFFSET, the mark where it was."
  (push-mark nil t)
  (let* ((row (/ offset hex-view--width))
         (column (+ hex-view--digits (* 3 (% offset hex-view--width))))
         (window (get-buffer-window))
         (spot (list row row (/ (window-body-height window) 2) column)))
    (if (and (romacs-list-rows-current-p) (romacs-list-goto row)) (move-to-column column)
      (hex-view--show `(:windows (,window . ,spot) ,@(assq-delete-all window (cdr (romacs-list-rows-spots))))))))

(defun hex-view--parse-offset (text)
  "The offset TEXT says, in decimal or, after 0x, in hex; or nil."
  (cond ((string-match-p "\\`0x[[:xdigit:]]+\\'" text) (string-to-number (substring text 2) 16))
        ((string-match-p "\\`[0-9]+\\'" text) (string-to-number text))))

(defun hex-view--parse-needle (text)
  "The bytes TEXT asks for: after 0x those its hex digits say, else its
own in UTF-8.  Nil when the digits are no whole bytes."
  (if (not (string-prefix-p "0x" text)) (encode-coding-string text 'utf-8)
    (let ((digits (replace-regexp-in-string "[ \t]" "" (substring text 2))))
      (when (string-match-p "\\`\\(?:[[:xdigit:]]\\{2\\}\\)+\\'" digits) (decode-hex-string digits)))))

;;;; Commands

(defun hex-view-goto (text)
  "Go to the byte at the offset TEXT says: decimal, or hex after 0x."
  (interactive "sOffset (0x for hex): " hex-view-mode)
  (let ((offset (or (hex-view--parse-offset text) (user-error "%s is no offset" text)))
        (size (car (hex-view--state hex-view--origin))))
    (unless (< offset size) (user-error "There are only %d bytes" size))
    (setq hex-view--search nil)
    (hex-view--go offset)))

(defun hex-view-search (text)
  "Go to the next bytes that TEXT says: text, or hex digits after 0x.
Nothing typed searches for the last again."
  (interactive (list (read-string (format-prompt "Search (text, or 0x bytes)" (car hex-view--history))
                                  nil 'hex-view--history (car hex-view--history)))
               hex-view-mode)
  (let* ((view (current-buffer)) (here (hex-view--offset)) (last hex-view--search)
         (needle (or (hex-view--parse-needle text) (user-error "%s is not whole bytes" text)))
         (search (list needle))
         (wanted-p (lambda () (and (buffer-live-p view) (eq search (buffer-local-value 'hex-view--search view)))))
         (at (progn
               (when (equal needle "") (user-error "Nothing to search for"))
               (setq hex-view--search search)
               (hex-view--find hex-view--origin needle (if (equal last (cons needle here)) (1+ here) here)
                               ;; Keys and other work go on meanwhile, the view's end or another search too.
                               (lambda () (accept-process-output nil 0.001) (funcall wanted-p))))))
    (cond ((not (funcall wanted-p)) (message "Search for %s dropped" text))
          ((not at)
           (with-current-buffer view (setq hex-view--search last))
           (user-error "No %s after here" text))
          (t (with-current-buffer view
               (setcdr search at)
               (if-let* ((window (get-buffer-window))) (with-selected-window window (hex-view--go at))
                 (hex-view--go at)))))))

(defun hex-view-refresh ()
  "Read a local file's bytes again.  Others are as when they were asked for."
  (interactive nil hex-view-mode)
  (setq hex-view--search nil)
  (unless (romacs-desktop-view-refill) (hex-view--show t)))

(defun hex-view--show (keep)
  "List the bytes anew; KEEP as `romacs-list-rows-show' takes it."
  (romacs-list-rows-show (hex-view--source hex-view--origin) nil keep)
  (romacs-desktop-view-settle))

;;;; The mode

(defun hex-view--header ()
  "The header line: the view's keys."
  (romacs-key-hints-after
   " " '((hex-view-search . "search") (hex-view-goto . "go to offset") (hex-view-refresh . "refresh") (quit-window . "close view"))
   'shadow))

(defvar-keymap hex-view-mode-map
  :doc "Keys of a hex view."
  :parent romacs-list-rows-mode-map
  "/" #'hex-view-search
  "o" #'hex-view-goto
  "g" #'hex-view-refresh
  "<remap> <isearch-forward>" #'hex-view-search
  "<remap> <goto-line>" #'hex-view-goto)

(define-derived-mode hex-view-mode romacs-list-rows-mode "Hex"
  "The bytes of a file, in hex and as text.
\\{hex-view-mode-map}"
  :interactive nil
  ;; As wide as its rows, and the three columns a list leaves free.
  (romacs-set-page-default (+ hex-view--digits (* 4 hex-view--width) 4))
  (setq-local desktop-save-buffer #'romacs-desktop-view-save
              romacs-list-rows-columns
              `(("Offset" 1 ,(1- hex-view--digits) :face shadow)
                ("Bytes" 2 ,(1- (* 3 hex-view--width)))
                ("Text" 3 ,hex-view--width :face font-lock-string-face))
              romacs-list-rows-slice 100   ; A row is made in Lisp.
              romacs-list-empty-function (lambda () (propertize "  No bytes." 'face 'shadow))
              header-line-format '((:eval (hex-view--header)))
              cursor-type t                ; It says which byte.
              revert-buffer-function (lambda (&rest _) (hex-view-refresh)))
  ;; It would make every row text.
  (remove-hook 'romacs-text-search-functions #'romacs-list-rows--bring-or-say t))

(romacs-desktop-view-define 'hex-view-mode
  :save (lambda ()
          (pcase hex-view--origin (`(file . ,name) `((,name) :spot ,(romacs-list-rows-spot)))))
  :fill (pcase-lambda (`(,name) how)
          (setq hex-view--origin (cons 'file name))
          (hex-view--show (plist-get how :spot)))
  :refresh #'hex-view-refresh)

(defun hex-view--open (name origin)
  "Show ORIGIN's bytes in the hex view for NAME."
  (let* ((name (format "*hex %s*" name)) (buffer (get-buffer name))
         (view (if (and buffer (eq (buffer-local-value 'major-mode buffer) 'hex-view-mode)) buffer
                 (generate-new-buffer name))))
    (pop-to-buffer-same-window view)
    (if (equal hex-view--origin origin) (hex-view-refresh)
      (hex-view-mode)
      (setq hex-view--origin origin)
      (hex-view--show nil))))

;;;###autoload
(defun hex-view-file (file)
  "Show FILE's bytes in hex and as text."
  (interactive "fView bytes of file: ")
  (let ((file (expand-file-name file)))
    (unless (file-regular-p file) (user-error "%s is no regular file" file))
    (hex-view--open (abbreviate-file-name file)
                    (if (file-remote-p file) (cons 'bytes (hex-view--read (cons 'file file) nil nil))
                      (cons 'file (file-truename file))))))

;;;###autoload
(defun hex-view ()
  "Show the current buffer's bytes in hex and as text: its file's, or its
own, as they would be saved, when it has none or was edited."
  (interactive)
  (if (and buffer-file-name (not (buffer-modified-p)) (file-exists-p buffer-file-name))
      (hex-view-file buffer-file-name)
    (let ((text (save-restriction (widen) (buffer-substring-no-properties (point-min) (point-max)))))
      (hex-view--open (buffer-name)
                      (cons 'bytes (if (multibyte-string-p text)
                                       (encode-coding-string text (or buffer-file-coding-system 'utf-8))
                                     text))))))

;;;###autoload
(defalias 'hexl-mode #'hex-view)

(provide 'hex-view)
;;; hex-view.el ends here
