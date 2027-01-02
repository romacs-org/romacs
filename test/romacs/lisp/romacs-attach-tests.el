;;; romacs-attach-tests.el --- Attachment preparation, editing and preview -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)
(require 'cl-lib)
(require 'romacs-attach)

(ert-deftest romacs-attach-glued-keeps-propertized-octets ()
  ;; With ASCII-neutral concat, an empty text prefix cannot widen high octets.
  (let* ((name (propertize (unibyte-string 255 ?\s ?x) 'face 'bold))
         (chip (romacs-attach--glued name)))
    (should (multibyte-string-p chip))
    (should (equal (string-to-list chip)
                   (list (unibyte-char-to-multibyte 255) ?\u00a0 ?x)))
    (should (eq (get-text-property 0 'face chip) 'bold))
    (should (equal (get-text-property 1 'display chip) '(space :width 1)))))

(ert-deftest romacs-attach-cache-directory-ignores-working-directory ()
  (dolist (directory '("/one/" "/two/"))
    (let ((default-directory directory))
      (cl-flet ((cache (value)
                  (with-environment-variables (("HOME" "/home/test") ("XDG_CACHE_HOME" value))
                    (romacs-attach-cache-directory))))
        (dolist (value '(nil "" "rel/cache"))
          (should (equal (cache value) "/home/test/.cache/romacs/attach/")))
        (should (equal (cache "/cache") "/cache/romacs/attach/"))))))

(ert-deftest romacs-attach-prepare-settles-a-failed-spawn ()
  (let* ((romacs-attach-jobs 2)
         (plan '(((:path "/tmp/first") :kind text) ((:path "/tmp/second") :kind text)))
         (spawn (symbol-function 'make-process))
         (outputs nil) (first nil) (results nil) (handle nil))
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-attach--program) (lambda () "sh"))
                  ((symbol-function 'romacs-attach--arguments) (lambda (&rest _) '("-c" "exec sleep 60")))
                  ((symbol-function 'make-process)
                   (lambda (&rest args)
                     (push (plist-get args :buffer) outputs)
                     (if first (error "Cannot start second helper")
                       (setq first (apply spawn args))))))
          (setq handle (romacs-attach-prepare plan temporary-file-directory
                                              (lambda (result) (push result results))))
          (accept-process-output nil 0.01)
          (should (equal results '((:error "Cannot start second helper"))))
          (should (plist-get handle :done))
          (should (zerop (plist-get handle :running)))
          (should-not (process-live-p first))
          (should-not (seq-some #'buffer-live-p outputs)))
      (when (process-live-p first) (delete-process first))
      (mapc (lambda (buffer) (when (buffer-live-p buffer) (kill-buffer buffer))) outputs))))

(defmacro romacs-attach-tests--editing (&rest body)
  "BODY in a tray of two chips in edit mode, its transient map private."
  (declare (indent 0))
  `(let ((overriding-terminal-local-map nil) (romacs-attach--edit-exit nil)
         (pre-command-hook pre-command-hook))
     (with-temp-buffer
       (setq-local romacs-attach--tray (list :redisplay #'ignore)
                   romacs-attach-items (list (list :id "a") (list :id "b")))
       (romacs-attach-edit)
       (unwind-protect (progn ,@body)
         (when romacs-attach--edit-exit (funcall romacs-attach--edit-exit))))))

(ert-deftest romacs-attach-caption-reads-with-edit-keys-set-aside ()
  ;; The prompt's keys are the minibuffer's; edit mode's are back after.
  (romacs-attach-tests--editing
    (cl-letf (((symbol-function 'read-string)
               (lambda (&rest _)
                 (should-not (memq romacs-attach-edit-map overriding-terminal-local-map))
                 "the log")))
      (should (equal (romacs-attach--read-caption) "the log")))
    (should (memq romacs-attach-edit-map overriding-terminal-local-map))))

(ert-deftest romacs-attach-caption-leaves-an-ended-edit-mode-ended ()
  ;; A command outside the prompt ends edit mode while it reads: its map
  ;; stays gone, not back to take every key.
  (romacs-attach-tests--editing
    (cl-letf (((symbol-function 'read-string)
               (lambda (&rest _) (funcall romacs-attach--edit-exit) "late")))
      (romacs-attach--read-caption))
    (should-not romacs-attach--edit-exit)
    (should-not (memq romacs-attach-edit-map overriding-terminal-local-map))))

(ert-deftest romacs-attach-view-reads-each-file-once-and-keeps-its-siblings ()
  (with-temp-buffer
    (let ((romacs-attach--view-buffer (buffer-name))
          (romacs-attach--view (list :thing "a" :siblings '("a" "b" "c") :zoom 1.0))
          reads)
      (cl-letf (((symbol-function 'romacs-attach-item)
                 (lambda (path)
                   (push path reads)
                   (list :name path :path path :mime "application/pdf" :bytes 12)))
                ((symbol-function 'romacs-layer-text-size) (lambda (&rest _) '(12 . 3)))
                ((symbol-function 'romacs-popup-show) #'ignore))
        (romacs-attach-view-next 1)
        (should (string-prefix-p "b  12 B" (buffer-string)))
        (romacs-attach-view-next 1)
        (should (string-prefix-p "c  12 B" (buffer-string)))
        (should (equal reads '("c" "b")))
        ;; A card cut short is no text to read on.
        (cl-letf (((symbol-function 'romacs-layer-text-size) (lambda (&rest _) '(12 . 99))))
          (romacs-attach-view-next 1))
        (should (string-search "o open" (romacs-attach--view-footer 80)))
        ;; A long text has more than was read of it, though that all shows.
        (cl-letf (((symbol-function 'romacs-attach-item)
                   (lambda (path) (list :name path :path path :mime "text/plain" :bytes (1+ romacs-attach-view-text-bytes))))
                  ((symbol-function 'romacs-attach-render) (lambda (&rest _) (current-buffer)))
                  ((symbol-function 'romacs-layer-text-size) (lambda (&rest _) '(12 . 1))))
          (romacs-attach-view-next 1))
        (should (string-search "o read all" (romacs-attach--view-footer 80))))))
  ;; In a tiny frame, 114 pixels are the title, two lines, the gap and the footer.
  (cl-letf (((symbol-function 'frame-char-height) (lambda (&rest _) 25))
            ((symbol-function 'frame-pixel-height) (lambda (&rest _) 150))
            ((symbol-function 'frame-native-height) (lambda (&rest _) 150))
            ((symbol-function 'romacs-chrome-top) (lambda (&rest _) 6))
            ((symbol-function 'romacs-popup-padding) (lambda (&rest _) 12)))
    (should (= (cdr (romacs-attach--view-box)) 50)))
  ;; A narrow title gives up the bytes, then the dimensions, then the name.
  (let ((image '(:name "a-wide-map.png" :pixels (2160 . 544) :bytes 12)))
    (should (equal (mapcar (lambda (columns) (substring-no-properties (romacs-attach--title image columns))) '(32 31 25 24 14))
                   '("a-wide-map.png  2160×544 · 12 B" "a-wide-map.png  2160×544" "a-wide-map.png  2160×544" "a-wide-map.png" "a-wi…-map.png")))))

(ert-deftest romacs-attach-view-video-starts-on-demand-and-releases-on-switch ()
  (require 'romacs-media)
  (require 'romacs-media-client)
  (with-temp-buffer
    (let ((romacs-attach--view-buffer (buffer-name))
          (movie '(:name "film.mp4" :path "/film.mp4" :mime "video/mp4" :bytes 42))
          (events nil))
      (cl-letf (((symbol-function 'romacs-media-client-open)
                 (lambda (file ready status _error)
                   (push file events) (funcall ready 17) (funcall status '((width . 1280)))))
                ((symbol-function 'romacs-media-client-close) (lambda () (push 'closed events)))
                ((symbol-function 'romacs-media-client-command)
                 (lambda (&rest args) (should (equal args '("cycle" "pause"))) (push 'paused events))))
        (romacs-attach-render movie 640 360)
        (should-not events)
        (romacs-attach-view-play)
        (should (equal (overlay-get romacs-media-preview--content 'display)
                       '(surface :id 17 :fit contain :width 640 :height 360)))
        (should (romacs-media-preview-resize "/film.mp4" 320 180))
        (should (equal (overlay-get romacs-media-preview--content 'display)
                       '(surface :id 17 :fit contain :width 320 :height 180)))
        (romacs-attach-view-play)
        (romacs-attach-render '(:name "a.pdf" :path "/a.pdf" :mime "application/pdf" :bytes 12) 640 360)
        (should (equal events '(closed paused "/film.mp4")))
        (should-not romacs-media-preview--content)))))

(ert-deftest romacs-attach-view-only-relevant-keys ()
  (should (eq (lookup-key romacs-attach-view-map [escape]) #'romacs-attach-view-quit))
  (should (eq (lookup-key romacs-attach-edit-map [escape]) #'romacs-attach-edit-quit))
  (let ((map romacs-attach-view-map)
        (romacs-attach--view (list :image nil :playable nil)))
    (should-not (keymap-lookup map "+"))
    (with-temp-buffer
      (use-local-map map)
      (should (equal (substring-no-properties (romacs-attach--view-footer 80)) "q close  n next  p prev  o open  w copy path"))
      ;; The way out is the last to go where the viewer is narrow.
      (should (equal (substring-no-properties (romacs-attach--view-footer 12)) "q close"))
      ;; A text that goes on below says how to read it all, first after that.
      (setq romacs-attach--view (list :more t))
      (should (equal (substring-no-properties (romacs-attach--view-footer 80)) "q close  o read all  n next  p prev  w copy path"))
      (should (equal (substring-no-properties (romacs-attach--view-footer 20)) "q close  o read all")))
    (setq romacs-attach--view '(:image t))
    (should-not (keymap-lookup map "SPC"))
    (should (eq (keymap-lookup map "+") 'romacs-attach-view-zoom-in))
    (setq romacs-attach--view '(:playable t))
    (should (eq (keymap-lookup map "SPC") 'romacs-attach-view-play))
    (should-not (keymap-lookup map "+"))))

(ert-deftest romacs-attach-a-row-holds-its-width-and-the-selected-chip ()
  ;; However many files and however long their names: a row that ran over
  ;; would lose its end, and a selection outside it could not be seen.
  (with-temp-buffer
    (setq-local romacs-attach--tray (list :redisplay #'ignore)
                romacs-attach-items
                (mapcar (lambda (i) (list :id (number-to-string i) :bytes 9 :path "/none.png"
                                          :mime (if (cl-oddp i) "image/png" "video/mp4")
                                          :pixels (and (cl-oddp i) '(64 . 48))
                                          :name (make-string 40 ?n)))
                        (number-sequence 1 9)))
    (plist-put romacs-attach--tray :plan (mapcar #'list romacs-attach-items))
    (dolist (columns '(60 90 200))
      (dolist (selected '(nil "1" "5" "9"))
        (setq romacs-attach--selected selected)
        (let ((row (romacs-attach-tray-row columns 40)))
          (should (<= (string-width row) columns))
          (should-not (string-search "\n" row))
          (should (seq-some (lambda (i) (equal (get-text-property i 'romacs-attach-id row) (or selected "9")))
                            (number-sequence 0 (1- (length row)))))
          ;; An image's chip has no name: the row's end says the lit one's, and
          ;; with none lit names none, which would be a guess.
          (should (if selected (string-search "nn" row (string-search selected row))
                    (string-suffix-p "9\u00a0files" row))))))))

(ert-deftest romacs-attach-glyph-falls-back-when-role-blank ()
  (let ((roles romacs-icons-roles)
        (romacs-icons-mode nil))
    (unwind-protect
        (progn
          (setopt romacs-icons-roles '((attachment nil nil nil) (warning nil nil nil)))
          (should (equal (romacs-attach--glyph 'attachment)
                         (romacs-icons-shipped-text 'attachment)))
          (should (equal (romacs-attach--glyph 'warning)
                         (romacs-icons-shipped-text 'warning))))
      (setopt romacs-icons-roles roles))))

(ert-deftest romacs-attach-chip-preserves-legacy-role-and-agent-glyph-overrides ()
  (require 'romacs-agent-log-attach)
  (let ((roles romacs-icons-roles)
        (glyphs romacs-agent-glyph-alist)
        (romacs-icons-ascii t)
        (item '(:id "1" :name "note.txt" :path "/tmp/note.txt" :mime "text/plain" :bytes 10)))
    (unwind-protect
        (progn
          ;; Legacy `agent-attachment' role customization still applies to chips.
          (setopt romacs-icons-roles '((agent-attachment "nf-oct-star" nil "A")))
          (with-temp-buffer
            (setq-local romacs-attach--tray (list :consumer 'agent-chat :plan (list (list item :kind 'path)))
                        romacs-attach-items (list item))
            (should (string-prefix-p "1\u00a0A\u00a0note.txt"
                                     (substring-no-properties (romacs-attach-tray-row 80 40)))))
          ;; `romacs-agent-glyph-alist' overrides still apply in the agent-chat consumer.
          (setopt romacs-agent-glyph-alist (cons '(attachment . "P") (cons '(warning . "!") glyphs)))
          (with-temp-buffer
            (setq-local romacs-attach--tray (list :consumer 'agent-chat :plan (list (list item :refused "no")))
                        romacs-attach-items (list item))
            (should (string-prefix-p "1\u00a0P\u00a0note.txt\u00a0!\u00a0no"
                                     (substring-no-properties (romacs-attach-tray-row 80 40))))))
      (setopt romacs-icons-roles roles)
      (setopt romacs-agent-glyph-alist glyphs))))

;;; romacs-attach-tests.el ends here
