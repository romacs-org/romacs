;;; romacs-bloodshot-review.el --- Review Bloodshot frames and settings  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Small frame-review buffer for Bloodshot JSON projects, trusted film
;; executables, built .blood examples and demo films.  One job runs at
;; a time; step or seek stills, revise settings, jump to source, export.

;;; Code:

(require 'seq)
(require 'subr-x)
(require 'romacs-video)
(require 'romacs-key-hint)
(require 'romacs-menu-registry)
(require 'romacs-view-keys)
(require 'romacs-ui-faces)

(declare-function romacs-bloodshot-still "romacs-bloodshot-project" (project frame output &optional done))
(declare-function romacs-bloodshot-render "romacs-bloodshot-project" (project output &optional from to done))
(declare-function romacs-bloodshot-film-still "romacs-bloodshot-film" (film frame output &optional settings done))
(declare-function romacs-bloodshot-film-render "romacs-bloodshot-film" (film output &optional settings done))
(declare-function romacs-image-header-size "crates/romacs-vm/src/prims/graphics.rs" (file))

(defvar-local romacs-bloodshot-review--state nil
  "State plist owned by a `romacs-bloodshot-review-mode' buffer.")

(defun romacs-bloodshot-review--source-file (src)
  (and (stringp src) (or (string-suffix-p ".json" src t) (string-suffix-p ".blood" src)) src))

(defun romacs-bloodshot-review--classify (src)
  (cond
   ((memq src '(celadon copper_relay)) (cons 'film src))
   ((stringp src)
    (let ((p (romacs-video--source src)))
      (cond ((string-suffix-p ".json" p t) (cons 'project p))
            ((or (string-suffix-p ".blood" p) (file-executable-p p)) (cons 'film p))
            (t (user-error "Choose a .json, .blood, trusted executable or demo: %s" p)))))
   (t (user-error "Choose a .json, .blood, trusted executable or demo: %S" src))))

(defun romacs-bloodshot-review--settings (settings)
  (unless (proper-list-p settings) (user-error "Settings must be an alist of (NAME . VALUE) strings"))
  (mapcar (lambda (p)
            (unless (and (consp p) (stringp (car p)) (stringp (cdr p))
                         (not (string-empty-p (car p))) (not (string-match-p "=" (car p))))
              (user-error "Setting must be (NAME . VALUE) without '=': %S" p))
            (cons (car p) (cdr p)))
          settings))

(defun romacs-bloodshot-review--parse-rate (rate)
  (cond ((numberp rate) (and (> rate 0) (float rate)))
        ((and (stringp rate) (string-match "\\`\\([0-9.]+\\)/\\([0-9.]+\\)\\'" rate))
         (let ((n (string-to-number (match-string 1 rate))) (d (string-to-number (match-string 2 rate))))
           (and (> n 0) (> d 0) (/ (float n) d))))
        ((and (stringp rate) (string-match-p "\\`[0-9.]+\\'" rate))
         (let ((n (string-to-number rate))) (and (> n 0) (float n))))))

(defun romacs-bloodshot-review--compact-error (raw frame)
  (let* ((text (or raw "Bloodshot failed"))
         (jmsg (when (string-match "{.*}" text)
                 (condition-case nil
                     (let ((o (json-parse-string (match-string 0 text) :object-type 'plist)))
                       (or (plist-get o :message) (plist-get o :error)))
                   (error nil))))
         (msg (string-trim (replace-regexp-in-string
                            "[\r\n\t ]+" " "
                            (or jmsg (replace-regexp-in-string
                                      "\\`exited abnormally with code [0-9]+[\n\r ]*" "" text))))))
    (cond
     ((and (integerp frame) (string-match "within \\[0,\\([0-9]+\\))" msg))
      (let ((n (string-to-number (match-string 1 msg))))
        (if (> n 0) (format "Frame %d is outside 0..%d — press j to seek" frame (1- n))
          "Project has no frames — press o to edit source")))
     ((integerp frame)
      (format "Frame %d — %s" frame (if (string-empty-p msg) "Bloodshot failed — press g to retry" msg)))
     ((string-empty-p msg) "Bloodshot failed — press g to retry")
     (t msg))))

(defun romacs-bloodshot-review--fmt-s (s)
  (if s (mapconcat (lambda (p) (concat (car p) "=" (cdr p))) s ", ") "(default)"))

(defun romacs-bloodshot-review--frame-line (st)
  (let* ((requested (plist-get st :frame))
         (shown (plist-get (plist-get st :still) :frame))
         (f (or shown requested))
         (info (plist-get st :info)) (n (plist-get info :frames)) (fps (plist-get info :fps))
         (parts (delq nil (list (if (and n (> n 0)) (format "Frame %d / %d" f (1- n)) (format "Frame %d" f))
                                (when (and (eq (plist-get st :status) 'loading) (/= f requested))
                                  (format "seeking %d" requested))
                                (when (and fps (> fps 0)) (format "%.3f s" (/ (float f) fps)))))))
    (concat (propertize (string-join parts " · ") 'face 'bold)
            (pcase (plist-get st :status)
              ('loading (propertize "  rendering…" 'face 'romacs-ui-muted))
              ('exporting (propertize "  exporting…" 'face 'romacs-ui-accent))
              ('cancelled (propertize "  cancelled" 'face 'romacs-ui-warning))
              (_ "")))))

(defun romacs-bloodshot-review--fmt-export (info png-p)
  (let* ((path (abbreviate-file-name (plist-get info :path))) (s (plist-get info :settings))
         (from (plist-get info :from)) (to (plist-get info :to))
         (note (cond (png-p (concat (format "frame %d" (plist-get info :frame))
                                    (when s (concat ", " (romacs-bloodshot-review--fmt-s s)))))
                     (to (format "frames [%d, %d)" (or from 0) to))
                     (from (format "from %d" from))
                     (s (romacs-bloodshot-review--fmt-s s))
                     (t "full"))))
    (format "%s (%s)" path note)))

(defun romacs-bloodshot-review--buf (&optional buffer)
  (let ((buf (or buffer (current-buffer))))
    (unless (and (buffer-live-p buf)
                 (with-current-buffer buf
                   (and (derived-mode-p 'romacs-bloodshot-review-mode) romacs-bloodshot-review--state)))
      (user-error "Not a Bloodshot review buffer"))
    buf))

(defun romacs-bloodshot-review--delete (path)
  (when (and (stringp path) (file-exists-p path))
    (let ((delete-by-moving-to-trash nil))
      (condition-case nil (delete-file path) (file-error nil)))))

(defun romacs-bloodshot-review--cancel-job (st)
  ;; Cancelling the old process can admit a newer seek during cleanup.
  (let ((gen (1+ (plist-get st :gen))) (job (plist-get st :job)))
    (plist-put st :gen gen)
    (plist-put st :job nil)
    (plist-put st :job-kind nil)
    (when job (romacs-video-cancel job))
    gen))

(defun romacs-bloodshot-review--error (st)
  (or (plist-get st :export-error) (plist-get st :error)))

(defun romacs-bloodshot-review--cleanup ()
  (when-let* ((st romacs-bloodshot-review--state))
    (setq romacs-bloodshot-review--state nil)
    (romacs-bloodshot-review--cancel-job st)
    (let ((dir (plist-get st :temp-dir)) (delete-by-moving-to-trash nil))
      (when (and (stringp dir) (file-directory-p dir))
        (condition-case nil (delete-directory dir t) (file-error nil))))))

(defun romacs-bloodshot-review--image (path)
  (when (and (display-graphic-p) (image-type-available-p 'png) (stringp path) (file-readable-p path))
    (let* ((win (or (get-buffer-window (current-buffer) t) (selected-window)))
           (bw (if (window-live-p win) (window-body-width win t) 800))
           (bh (if (window-live-p win) (window-body-height win t) 600))
           (ch (max 12 (frame-char-height (if (window-live-p win) (window-frame win) (selected-frame)))))
           (mw (max 160 (- bw 32))) (mh (max 120 (min (- bh (* 9 ch)) (round (* bh 0.72)))))
           (dims (and (fboundp 'romacs-image-header-size) (romacs-image-header-size path))))
      (if (and (consp dims) (> (car dims) 0) (> (cdr dims) 0))
          (let* ((fit (min (/ (float mw) (car dims)) (/ (float mh) (cdr dims))))
                 (sc (cond ((>= fit 2.0) (float (min 3 (floor fit)))) ((> fit 1.0) (min 2.0 fit)) (t fit))))
            (create-image path 'png nil :scale 1 :width (max 1 (round (* (car dims) sc)))))
        (create-image path 'png nil :max-width mw :max-height mh)))))

(defun romacs-bloodshot-review--header ()
  (when-let* ((st romacs-bloodshot-review--state))
    (romacs-view-keys-after
     " " (delq nil (list (when (memq (plist-get st :status) '(loading exporting))
                           '(romacs-bloodshot-review-cancel . "cancel"))
                         '(romacs-bloodshot-review-next-frame . "next")
                         '(romacs-bloodshot-review-previous-frame . "prev")
                         '(romacs-bloodshot-review-seek . "seek")
                         (when (eq (plist-get st :kind) 'film) '(romacs-bloodshot-review-set-setting . "setting"))
                         '(romacs-bloodshot-review-export-png . "png")
                         '(romacs-bloodshot-review-export-mp4 . "mp4")
                         (when (romacs-bloodshot-review--source-file (plist-get st :source))
                           '(romacs-bloodshot-review-open-source . "source"))
                         '(romacs-bloodshot-review-refresh . "rerender"))))))

(defun romacs-bloodshot-review--redraw ()
  (when-let* ((st romacs-bloodshot-review--state))
    (let* ((inhibit-read-only t) (pos (point)) (src (plist-get st :source))
           (still (plist-get st :still)) (path (plist-get still :path))
           (status (plist-get st :status)) (s (plist-get st :settings))
           (img (romacs-bloodshot-review--image path))
           (rows (delq nil (list (list "Source" (if (symbolp src) (symbol-name src) (abbreviate-file-name src)))
                                 (when (eq (plist-get st :kind) 'film)
                                   (list "Settings" (romacs-bloodshot-review--fmt-s s)
                                         (if s 'romacs-ui-accent 'romacs-ui-muted)))
                                 (when-let* ((p (plist-get st :exported-png)))
                                   (list "Export PNG" (romacs-bloodshot-review--fmt-export p t) 'romacs-ui-success))
                                 (when-let* ((m (plist-get st :exported-mp4)))
                                   (list "Export MP4" (romacs-bloodshot-review--fmt-export m nil) 'romacs-ui-success))
                                 (when-let* ((e (romacs-bloodshot-review--error st))) (list "Error" e 'romacs-ui-error))))))
      (setq mode-line-process (pcase status ('loading " · rendering…") ('exporting " · exporting…")))
      (with-silent-modifications
        (erase-buffer)
        (cond (img (insert-image img (format "[Still frame %d]" (plist-get still :frame))) (insert "\n\n"))
              ((and (stringp path) (file-readable-p path))
               (insert (propertize (format "[Still frame %d]" (plist-get still :frame)) 'face 'romacs-ui-muted) "\n\n"))
              ((eq status 'loading)
               (insert (propertize (format "Rendering frame %d…" (plist-get st :frame)) 'face 'romacs-ui-muted) "\n\n"))
              (t (insert (propertize "No rendered frame yet." 'face 'romacs-ui-muted) "\n\n")))
        (insert (romacs-bloodshot-review--frame-line st) "\n\n")
        (dolist (r rows)
          (insert (propertize (format "%-11s" (car r)) 'face 'romacs-ui-kv-label) " "
                  (if (nth 2 r) (propertize (cadr r) 'face (nth 2 r)) (cadr r)) "\n"))
        (goto-char (min pos (point-max))))
      (force-mode-line-update))))

(defun romacs-bloodshot-review--live-p (buf gen job)
  (and (buffer-live-p buf)
       (with-current-buffer buf
         (let ((st romacs-bloodshot-review--state))
           (and (derived-mode-p 'romacs-bloodshot-review-mode) st (eql (plist-get st :gen) gen)
                (let ((cur (plist-get st :job))) (or (null cur) (eq cur job))))))))

(defun romacs-bloodshot-review--track (buf gen kind job)
  "Adopt JOB only if BUF still wants request GEN after startup."
  (if (romacs-bloodshot-review--live-p buf gen job)
      (progn
        (when (eq (plist-get job :status) 'running)
          (setf (plist-get job :quiet) t
                (plist-get job :on-cancel)
                (lambda (cancelled)
                  (when (romacs-bloodshot-review--live-p buf gen cancelled)
                    (romacs-bloodshot-review-cancel buf))))
          (with-current-buffer buf
            (plist-put romacs-bloodshot-review--state :job job)))
        job)
    (romacs-video-cancel job)
    (when (eq kind 'preview)
      (romacs-bloodshot-review--delete (plist-get job :output)))
    nil))

(defun romacs-bloodshot-review--run (job-kind status frame start)
  (let* ((buf (current-buffer)) (st romacs-bloodshot-review--state))
    (when (eq (plist-get st :job-kind) 'export)
      (user-error "An export is running; wait or press c to cancel it"))
    (let ((gen (romacs-bloodshot-review--cancel-job st)))
      (when (romacs-bloodshot-review--live-p buf gen nil)
        (plist-put st :status status)
        (plist-put st :job-kind job-kind)
        (plist-put st :export-error nil)
        (when (eq job-kind 'preview) (plist-put st :error nil))
        (condition-case err
            (progn
              (romacs-bloodshot-review--redraw)
              (when (romacs-bloodshot-review--live-p buf gen nil)
                (romacs-bloodshot-review--track buf gen job-kind (funcall start gen))))
          (quit
           (when (romacs-bloodshot-review--live-p buf gen nil)
             (romacs-bloodshot-review-cancel buf))
           (signal (car err) (cdr err)))
          (error
           (when (romacs-bloodshot-review--live-p buf gen nil)
             (plist-put st :job-kind nil)
             (plist-put st :status 'error)
             (plist-put st (if (eq job-kind 'preview) :error :export-error)
                        (romacs-bloodshot-review--compact-error (error-message-string err) frame))
             (romacs-bloodshot-review--redraw))
           nil))))))

(defun romacs-bloodshot-review--apply (buf gen frame settings out job)
  (if (not (romacs-bloodshot-review--live-p buf gen job))
      (romacs-bloodshot-review--delete out)
    (with-current-buffer buf
      (let ((st romacs-bloodshot-review--state))
        (plist-put st :job nil) (plist-put st :job-kind nil)
        (if (eq (plist-get job :status) 'done)
            (let* ((old (plist-get (plist-get st :still) :path)) (res (plist-get job :result))
                   (info (plist-get st :info)) (n (plist-get job :total-frames))
                   (frames (or (and (integerp n) (> n 0) n) (plist-get info :frames)))
                   (fps (or (romacs-bloodshot-review--parse-rate (plist-get job :rate)) (plist-get info :fps))))
              (plist-put st :still (list :frame frame :path res :settings settings))
              (when (or frames fps) (plist-put st :info (list :frames frames :fps fps)))
              (plist-put st :status 'ready) (plist-put st :error nil)
              (unless (equal old res) (romacs-bloodshot-review--delete old)))
          (romacs-bloodshot-review--delete out)
          (plist-put st :status 'error)
          (plist-put st :error (romacs-bloodshot-review--compact-error (plist-get job :error) frame)))
        (romacs-bloodshot-review--redraw)))))

(defun romacs-bloodshot-review--render ()
  (let* ((buf (current-buffer)) (st romacs-bloodshot-review--state) (kind (plist-get st :kind))
         (src (plist-get st :source)) (frame (plist-get st :frame))
         (s (copy-alist (plist-get st :settings))) (dir (plist-get st :temp-dir)))
    (romacs-bloodshot-review--run
     'preview 'loading frame
     (lambda (gen)
       (let* ((out (expand-file-name (format "still-f%d-g%d.png" frame gen) dir))
              (cb (lambda (j) (romacs-bloodshot-review--apply buf gen frame s out j))))
         (if (eq kind 'project)
             (progn (unless (fboundp 'romacs-bloodshot-still) (require 'romacs-bloodshot-project))
                    (romacs-bloodshot-still src frame out cb))
           (unless (fboundp 'romacs-bloodshot-film-still) (require 'romacs-bloodshot-film))
           (romacs-bloodshot-film-still src frame out s cb)))))))

(put 'romacs-bloodshot-review--render 'romacs-lint-cost '(process . "renders a Bloodshot still"))

;;;###autoload
(defun romacs-bloodshot-review-context (&optional buffer)
  "Return a plist of source, frame, settings, displayed still and exports."
  (with-current-buffer (romacs-bloodshot-review--buf buffer)
    (let* ((st romacs-bloodshot-review--state) (still (plist-get st :still))
           (png (plist-get st :exported-png)) (mp4 (plist-get st :exported-mp4)) (info (plist-get st :info)))
      (list :kind (plist-get st :kind) :source (plist-get st :source) :frame (plist-get st :frame)
            :frames (plist-get info :frames) :fps (plist-get info :fps) :settings (copy-alist (plist-get st :settings))
            :status (plist-get st :status) :displayed-frame (plist-get still :frame)
            :displayed-settings (copy-alist (plist-get still :settings)) :still-path (plist-get still :path)
            :exported-png (plist-get png :path) :exported-png-info png
            :exported-mp4 (plist-get mp4 :path) :exported-mp4-info mp4
            :error (romacs-bloodshot-review--error st) :buffer (current-buffer)))))

(defun romacs-bloodshot-review-seek (frame &optional buffer)
  "Render nonnegative integer FRAME in BUFFER."
  (interactive (list (read-number "Frame: " (plist-get romacs-bloodshot-review--state :frame))) romacs-bloodshot-review-mode)
  (unless (natnump frame) (user-error "Frame must be a nonnegative integer: %S" frame))
  (with-current-buffer (romacs-bloodshot-review--buf buffer)
    (let ((st romacs-bloodshot-review--state))
      (when (eq (plist-get st :job-kind) 'export) (user-error "An export is running; wait or press c to cancel it"))
      (unless (eql (plist-get st :frame) frame) (plist-put st :exported-png nil))
      (plist-put st :frame frame) (romacs-bloodshot-review--render))))

(defun romacs-bloodshot-review-next-frame (&optional count buffer)
  "Step forward COUNT frames (default 1) in BUFFER."
  (interactive "p" romacs-bloodshot-review-mode)
  (with-current-buffer (romacs-bloodshot-review--buf buffer)
    (let* ((st romacs-bloodshot-review--state)
           (shown (plist-get (plist-get st :still) :frame))
           (base (if (or (not shown) (eq (plist-get st :status) 'loading))
                     (plist-get st :frame) shown)))
      (romacs-bloodshot-review-seek (max 0 (+ base (or count 1))) (current-buffer)))))

(defun romacs-bloodshot-review-previous-frame (&optional count buffer)
  "Step backward COUNT frames (default 1) in BUFFER."
  (interactive "p" romacs-bloodshot-review-mode)
  (romacs-bloodshot-review-next-frame (- (or count 1)) buffer))

(defun romacs-bloodshot-review-refresh (&optional buffer)
  "Rerender the current frame in BUFFER."
  (interactive nil romacs-bloodshot-review-mode)
  (with-current-buffer (romacs-bloodshot-review--buf buffer) (romacs-bloodshot-review--render)))

(defun romacs-bloodshot-review-cancel (&optional buffer)
  "Cancel the active preview or export job in BUFFER."
  (interactive nil romacs-bloodshot-review-mode)
  (with-current-buffer (romacs-bloodshot-review--buf buffer)
    (let ((st romacs-bloodshot-review--state))
      (when (plist-get st :job-kind)
        (plist-put st :status 'cancelled)
        (romacs-bloodshot-review--cancel-job st)
        (when (eq st romacs-bloodshot-review--state)
          (romacs-bloodshot-review--redraw))))))

(defun romacs-bloodshot-review-set-setting (name value &optional buffer)
  "Set film parameter NAME to VALUE in BUFFER and rerender (empty resets)."
  (interactive (list (read-string "Film parameter: ") (read-string "Value (empty to reset): ")) romacs-bloodshot-review-mode)
  (unless (and (stringp name) (not (string-empty-p name)) (not (string-match-p "=" name)))
    (user-error "Parameter name must be nonempty without '=': %S" name))
  (with-current-buffer (romacs-bloodshot-review--buf buffer)
    (let ((st romacs-bloodshot-review--state))
      (unless (eq (plist-get st :kind) 'film) (user-error "Settings apply only to Bloodshot films"))
      (when (eq (plist-get st :job-kind) 'export) (user-error "An export is running; wait or press c to cancel it"))
      (let* ((kept (seq-remove (lambda (p) (equal (car p) name)) (plist-get st :settings)))
             (next (if (or (null value) (equal value "")) kept
                     (unless (stringp value) (user-error "Value must be a string: %S" value))
                     (append kept (list (cons name value))))))
        (unless (equal next (plist-get st :settings)) (plist-put st :exported-png nil) (plist-put st :exported-mp4 nil))
        (plist-put st :settings next) (romacs-bloodshot-review--render)))))

(defun romacs-bloodshot-review-export-png (output &optional buffer done)
  "Stage and atomically publish BUFFER's displayed still to new PNG OUTPUT.
Never rerenders; return the shared video job and call DONE with it once."
  (interactive
   (let* ((st romacs-bloodshot-review--state)
          (f (or (plist-get (plist-get st :still) :frame) (plist-get st :frame))))
     (list (read-file-name "Export displayed PNG: " nil nil nil (format "frame-%d.png" f))))
   romacs-bloodshot-review-mode)
  (let ((dest (romacs-video--output (expand-file-name output) ".png")) (buf (romacs-bloodshot-review--buf buffer)))
    (with-current-buffer buf
      (let* ((st romacs-bloodshot-review--state) (still (plist-get st :still))
             (src (plist-get still :path)) (f (plist-get still :frame)) (s (copy-alist (plist-get still :settings))))
        (when (eq (plist-get st :job-kind) 'export) (user-error "An export is running; wait or press c to cancel it"))
        (unless (and (stringp src) (file-readable-p src)) (user-error "No displayed frame to export yet"))
        (let* ((cb (lambda (j)
                     (when (and (buffer-live-p buf) (eq (plist-get j :status) 'done))
                       (with-current-buffer buf
                         (when (and (derived-mode-p 'romacs-bloodshot-review-mode) romacs-bloodshot-review--state)
                           (plist-put romacs-bloodshot-review--state :exported-png
                                      (list :path (plist-get j :result) :frame f :settings s))
                           (romacs-bloodshot-review--redraw))))
                     (when done (funcall done j))))
               (job (romacs-video--job dest "Bloodshot" cb)))
          (condition-case err
              (let ((stage (romacs-video--temporary job))) (copy-file src stage t) (romacs-video--publish job stage))
            (error (romacs-video--finish job nil (error-message-string err))))
          job)))))

(defun romacs-bloodshot-review--finish-mp4 (buf gen from to s job done)
  (when (romacs-bloodshot-review--live-p buf gen job)
    (with-current-buffer buf
      (let ((st romacs-bloodshot-review--state))
        (plist-put st :job nil) (plist-put st :job-kind nil)
        (if (eq (plist-get job :status) 'done)
            (progn (plist-put st :exported-mp4 (list :path (plist-get job :result) :from from :to to :settings s))
                   (plist-put st :status (cond ((plist-get st :error) 'error)
                                               ((plist-get st :still) 'ready)
                                               (t 'cancelled))))
          (plist-put st :status 'error)
          (plist-put st :export-error (romacs-bloodshot-review--compact-error (plist-get job :error) nil)))
        (romacs-bloodshot-review--redraw)))
    (when done (funcall done job))))

(defun romacs-bloodshot-review-export-mp4 (output &optional from to buffer done)
  "Export BUFFER's source to a new MP4 at OUTPUT (projects accept FROM/TO).
Tracks the export as the active job so `c' and killing the buffer cancel it."
  (interactive
   (let* ((st romacs-bloodshot-review--state) (proj (eq (plist-get st :kind) 'project))
          (out (read-file-name "Export MP4: " nil nil nil "render.mp4"))
          (from (when (and proj current-prefix-arg) (read-number "First frame: " (plist-get st :frame))))
          (to (when (and proj current-prefix-arg) (read-number "End frame (exclusive): " (1+ from)))))
     (list out from to))
   romacs-bloodshot-review-mode)
  (let ((dest (romacs-video--output (expand-file-name output) ".mp4")) (buf (romacs-bloodshot-review--buf buffer)))
    (with-current-buffer buf
      (let* ((st romacs-bloodshot-review--state) (kind (plist-get st :kind))
             (src (plist-get st :source)) (s (copy-alist (plist-get st :settings))))
        (when (and (eq kind 'film) (or from to)) (user-error "Frame range export applies only to projects"))
        (romacs-bloodshot-review--run
         'export 'exporting nil
         (lambda (gen)
           (let ((cb (lambda (j) (romacs-bloodshot-review--finish-mp4 buf gen from to s j done))))
             (if (eq kind 'project)
                 (progn (unless (fboundp 'romacs-bloodshot-render) (require 'romacs-bloodshot-project))
                        (romacs-bloodshot-render src dest from to cb))
               (unless (fboundp 'romacs-bloodshot-film-render) (require 'romacs-bloodshot-film))
               (romacs-bloodshot-film-render src dest s cb)))))))))

(defun romacs-bloodshot-review-open-source (&optional buffer)
  "Visit the editable .json or .blood source of BUFFER in another window."
  (interactive nil romacs-bloodshot-review-mode)
  (with-current-buffer (romacs-bloodshot-review--buf buffer)
    (let ((file (romacs-bloodshot-review--source-file (plist-get romacs-bloodshot-review--state :source))))
      (unless (and file (file-readable-p file)) (user-error "No editable source file for this review"))
      (find-file-other-window file))))

(defvar-keymap romacs-bloodshot-review-mode-map
  :doc "Keymap for `romacs-bloodshot-review-mode'." :parent special-mode-map
  "n" #'romacs-bloodshot-review-next-frame "f" #'romacs-bloodshot-review-next-frame "<right>" #'romacs-bloodshot-review-next-frame
  "p" #'romacs-bloodshot-review-previous-frame "b" #'romacs-bloodshot-review-previous-frame "<left>" #'romacs-bloodshot-review-previous-frame
  "j" #'romacs-bloodshot-review-seek "M-g g" #'romacs-bloodshot-review-seek "s" #'romacs-bloodshot-review-set-setting
  "w" #'romacs-bloodshot-review-export-png "e" #'romacs-bloodshot-review-export-mp4 "o" #'romacs-bloodshot-review-open-source
  "g" #'romacs-bloodshot-review-refresh "c" #'romacs-bloodshot-review-cancel "?" #'romacs-mode-menu)

(romacs-mode-menu-annotate-default romacs-bloodshot-review-mode-map
  :description "Bloodshot Review" :exit-key "C-g" :group "Frames"
  romacs-bloodshot-review-next-frame "Next frame" romacs-bloodshot-review-previous-frame "Previous frame"
  romacs-bloodshot-review-seek "Seek frame" romacs-bloodshot-review-refresh "Rerender"
  :group ("Film" :if (lambda () (eq (plist-get romacs-bloodshot-review--state :kind) 'film)))
  romacs-bloodshot-review-set-setting "Revise setting"
  :group "Export"
  romacs-bloodshot-review-export-png "Export displayed PNG" romacs-bloodshot-review-export-mp4 "Export MP4"
  romacs-bloodshot-review-open-source
  ("Open source" :if (lambda () (and (romacs-bloodshot-review--source-file (plist-get romacs-bloodshot-review--state :source)) t)))
  romacs-bloodshot-review-cancel "Cancel" quit-window "Quit")

(define-derived-mode romacs-bloodshot-review-mode special-mode "Bloodshot Review"
  "Major mode for reviewing Bloodshot frames, settings and exports.
Killing the buffer cancels any active preview or export job and
deletes temporary preview files, leaving exported files intact.\n\n\\{romacs-bloodshot-review-mode-map}"
  :interactive nil
  (buffer-disable-undo)
  (setq-local truncate-lines t cursor-type nil header-line-format '(:eval (romacs-bloodshot-review--header)))
  (add-hook 'kill-buffer-hook #'romacs-bloodshot-review--cleanup nil t)
  (add-hook 'change-major-mode-hook #'romacs-bloodshot-review--cleanup nil t)
  (add-hook 'window-size-change-functions
            (lambda (w)
              (when (window-live-p w)
                (with-current-buffer (window-buffer w)
                  (when (and (derived-mode-p 'romacs-bloodshot-review-mode) (plist-get romacs-bloodshot-review--state :still))
                    (romacs-bloodshot-review--redraw)))))
            nil t))

(romacs-mode-menu-register-default 'romacs-bloodshot-review-mode 'romacs-bloodshot-review-mode-map)

(defun romacs-bloodshot-review--read-source ()
  (let* ((visited (and buffer-file-name (romacs-bloodshot-review--source-file buffer-file-name)))
         (file-choice "Trusted file (.json, .blood, executable)")
         (choices (append (when visited (list visited)) (list "celadon" "copper_relay" file-choice)))
         (pick (completing-read "Review Bloodshot: " choices nil t nil nil (car choices))))
    (pcase pick
      ("celadon" 'celadon) ("copper_relay" 'copper_relay)
      ((pred (equal file-choice)) (read-file-name "Bloodshot .json, .blood, or trusted film executable: " nil nil t))
      (_ pick))))

;;;###autoload
(defun romacs-bloodshot-review (source &optional frame settings)
  "Review Bloodshot SOURCE at nonnegative FRAME with optional film SETTINGS.
SOURCE is a .json project, trusted film executable, built .blood
example or demo symbol (`celadon' or `copper_relay').
An interactive reopen switches to the existing review buffer keeping
its frame and settings; a Lisp call applies FRAME (default 0) and
SETTINGS (default nil).  Return the review buffer."
  (interactive (list (romacs-bloodshot-review--read-source)))
  (let* ((interactive-p (called-interactively-p 'any))
         (pair (romacs-bloodshot-review--classify source)) (kind (car pair)) (canon (cdr pair))
         (target (if (null frame) 0 (if (natnump frame) frame (user-error "Frame must be nonnegative: %S" frame))))
         (norm (romacs-bloodshot-review--settings settings))
         (label (if (symbolp canon) (symbol-name canon) (file-name-nondirectory canon)))
         (existing (seq-find (lambda (b)
                               (with-current-buffer b
                                 (and (derived-mode-p 'romacs-bloodshot-review-mode)
                                      (equal (plist-get romacs-bloodshot-review--state :source) canon))))
                             (buffer-list))))
    (when (and (eq kind 'project) norm) (user-error "Settings apply only to Bloodshot films"))
    (if (and interactive-p existing)
        (progn (pop-to-buffer existing) existing)
      (let ((buf (or existing (generate-new-buffer (format "*Bloodshot Review: %s*" label)))))
        (with-current-buffer buf
          (unless (derived-mode-p 'romacs-bloodshot-review-mode) (romacs-bloodshot-review-mode))
          (if romacs-bloodshot-review--state
              (let ((st romacs-bloodshot-review--state))
                (when (eq (plist-get st :job-kind) 'export) (user-error "An export is running; wait or press c to cancel it"))
                (unless (eql (plist-get st :frame) target) (plist-put st :exported-png nil))
                (unless (equal (plist-get st :settings) norm) (plist-put st :exported-png nil) (plist-put st :exported-mp4 nil))
                (plist-put st :frame target) (plist-put st :settings norm))
            (setq romacs-bloodshot-review--state
                  (list :kind kind :source canon :frame target :settings norm :status 'loading
                        :gen 0 :job nil :job-kind nil :still nil :info nil
                        :exported-png nil :exported-mp4 nil :error nil :export-error nil
                        :temp-dir (make-temp-file "romacs-bloodshot-review-" t))))
          (romacs-bloodshot-review--render))
        (pop-to-buffer buf) buf))))

(provide 'romacs-bloodshot-review)
;;; romacs-bloodshot-review.el ends here
