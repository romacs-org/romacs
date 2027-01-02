;;; dired-listing-tests.el --- Tests for captured Dired listings  -*- lexical-binding: t; -*-

(require 'cl-lib)
(require 'dired)
(require 'ert)
(require 'ert-x)

(defun dired-listing-tests--snapshot (dir switches &optional inherited)
  (let ((dired-free-space nil)
        (dired-make-directory-clickable nil)
        (dired-use-ls-dired t)
        (file-name-coding-system 'utf-8-unix)
        (decode (symbol-function 'romacs--decode-dired-listing))
        (capture (symbol-function 'files--capture-dired-listing-p))
        (attempts 0)
        (decoded 0)
        buffer)
    (cl-letf (((symbol-function 'romacs--decode-dired-listing)
               (lambda (&rest args)
                 (cl-incf attempts)
                 (let ((text (apply decode args)))
                   (when text (cl-incf decoded))
                   text)))
              ((symbol-function 'files--capture-dired-listing-p)
               (if inherited #'ignore capture)))
      (unwind-protect
          (progn
            (setq buffer (dired-noselect dir switches))
            (with-current-buffer buffer
              (list attempts decoded (buffer-string) (point))))
        (when (buffer-live-p buffer)
          (kill-buffer buffer))))))

(defun dired-listing-tests--compare (dir switches &optional declined)
  (pcase-let ((`(,attempts ,decoded ,text ,point)
               (dired-listing-tests--snapshot dir switches))
              (`(0 0 ,old-text ,old-point)
               (dired-listing-tests--snapshot dir switches t)))
    (should (= attempts 1))
    (should (= decoded (if declined 0 1)))
    (should (equal-including-properties text old-text))
    (should (= point old-point))))

(ert-deftest dired-listing-native-filename-offsets ()
  (let ((dir (make-temp-file "dired-offsets-" t)))
    (unwind-protect
        (progn
          (dolist (name '("a-é.txt" "b-\rname" "c-\nname" "z-later"))
            (write-region "x" nil (expand-file-name name dir) nil 'silent))
          (set-file-modes (expand-file-name "z-later" dir) #o755)
          (make-symbolic-link "a-é.txt" (expand-file-name "l-link" dir))
          (dired-listing-tests--compare dir "-alF"))
      (delete-directory dir t))))

(ert-deftest dired-listing-native-empty-and-recursive ()
  (let ((dir (make-temp-file "dired-footers-" t)))
    (unwind-protect
        (progn
          (dired-listing-tests--compare dir "-l")
          (let ((sub (expand-file-name "é" dir)))
            (make-directory sub)
            (write-region "x" nil (expand-file-name "inner" sub) nil 'silent))
          (dired-listing-tests--compare dir "-alR"))
      (delete-directory dir t))))

(ert-deftest dired-listing-native-declines-invalid-utf8 ()
  (let ((dir (make-temp-file "dired-byte-name-" t)))
    (unwind-protect
        (let ((name (expand-file-name (concat "bad-" (unibyte-string 255)) dir)))
          (write-region "x" nil name nil 'silent)
          (dired-listing-tests--compare dir "-al" t))
      (delete-directory dir t))))

(ert-deftest dired-listing-native-declines-malformed-footer ()
  (dolist (offsets '("2" "+2 6" "2 6 3 6" "6 2" "2 999" "2 5" "3 6" "2 6 18446744073709551616 0"))
    (let ((raw (encode-coding-string
                (concat "  ébc\n//DIRED// " offsets "\n//DIRED-OPTIONS// --quoting-style=literal\n")
                'utf-8-unix)))
      (should-not (romacs--decode-dired-listing raw 'utf-8-unix))))
  (should-not (romacs--decode-dired-listing
               "  total 0\n//DIRED-OPTIONS// --quoting-style=literal\n" 'utf-8-dos)))

(ert-deftest dired-listing-capture-keeps-stderr-fallback ()
  (let ((error-file (make-temp-file "dired-stderr-"))
        (raw "  total 0\n//DIRED-OPTIONS// --quoting-style=literal\n")
        (insert-directory-program "/bin/sh")
        (coding-system-for-read 'no-conversion))
    (unwind-protect
        (progn
          (with-temp-buffer
            (should-not
             (files--insert-dired-output
              (list "-c" "printf '%s' \"$1\"; printf warning >&2" "dired-test" raw)
              error-file 'utf-8-unix))
            (should (equal (buffer-string) raw))
            (should (= (point) (point-max))))
          (with-temp-buffer
            (insert-file-contents error-file)
            (should (equal (buffer-string) "warning"))))
      (delete-file error-file))))

(ert-deftest dired-listing-observers-use-inherited-path ()
  (let ((dir (make-temp-file "dired-observer-" t))
        (decode (symbol-function 'romacs--decode-dired-listing))
        (calls 0))
    (unwind-protect
        (progn
          (write-region "x" nil (expand-file-name "first" dir) nil 'silent)
          (write-region "x" nil (expand-file-name "zz-blob-é\r-tail.txt" dir) nil 'silent)
          (cl-letf (((symbol-function 'romacs--decode-dired-listing)
                     (lambda (&rest args)
                       (cl-incf calls)
                       (apply decode args))))
            (with-temp-buffer
              (let (observed (changes 0))
                (add-hook 'after-change-functions
                          (lambda (beg end _old)
                            (cl-incf changes)
                            (unless observed
                              (save-excursion
                                (goto-char beg)
                                (when (search-forward "zz-blob-" end t)
                                  (setq observed (copy-marker (point)))))))
                          nil t)
                (insert-directory dir "--dired -N -al" nil t)
                (should (zerop calls))
                (should (> changes 2))
                (goto-char (point-min))
                (search-forward "zz-blob-")
                (should (= (marker-position observed) (match-beginning 0)))
                (should (get-text-property (marker-position observed) 'dired-filename))))))
      (delete-directory dir t))))

(ert-deftest dired-listing-partial-output-on-quit ()
  (let ((error-file (make-temp-file "dired-stderr-"))
        (partial (string-to-multibyte (concat "partial-" (unibyte-string 255))))
        (insert-directory-program "/bin/sh")
        (coding-system-for-read 'no-conversion)
        (run (symbol-function 'call-process))
        capture)
    (unwind-protect
        (cl-letf (((symbol-function 'call-process)
                   (lambda (&rest args)
                     (setq capture (car (nth 2 args)))
                     (should (eql (apply run args) 0))
                     (signal 'quit nil))))
          (with-temp-buffer
            (insert "prefix")
            (should (eq 'quit (condition-case nil
                                  (files--insert-dired-output
                                   '("-c" "printf 'partial-\\377'")
                                   error-file 'utf-8-unix)
                                (quit 'quit))))
            (should (equal (buffer-string)
                           (string-to-multibyte (concat "prefix" partial))))
            (should (= (point) (point-max)))
            (should-not (buffer-live-p capture))))
      (delete-file error-file))))

;; Other turns run while `ls' does: DURING runs as one, its dynamic
;; bindings its own, in the emptied buffer.  It must not list there too.
(defmacro dired-listing-tests--while-listing (during &rest body)
  (declare (indent 1))
  `(let* ((dir (make-temp-file "dired-turns-" t)) (listings 0) listing (dired-listing-switches "-l")
          (file (expand-file-name "a" dir)) (real (symbol-function 'dired-insert-directory)) buffer)
     (write-region "x" nil file nil 'silent)
     (unwind-protect
         (progn
           (setq buffer (dired-noselect dir))
           (with-current-buffer buffer
             (cl-letf (((symbol-function 'dired-insert-directory)
                        (lambda (&rest args)
                          (should-not listing)
                          (cl-incf listings)
                          (setq listing t)
                          (let ((dired--reverting nil)) ,during)
                          (setq listing nil)
                          (apply real args))))
               ,@body)))
       (when (buffer-live-p buffer) (kill-buffer buffer))
       (delete-directory dir t))))

(ert-deftest dired-listing-a-revert-during-another-keeps-the-marks ()
  (dired-listing-tests--while-listing (when (= listings 1) (revert-buffer))
    (dired-goto-file file)
    (dired-mark 1)
    (revert-buffer)
    ;; The one under way read the directory again for the one it refused.
    (should (= listings 2))
    (should (equal (dired-get-marked-files nil 'marked) (list file)))
    (should-not dired--revert-state)))

(ert-deftest dired-listing-new-switches-during-a-revert-are-shown ()
  (dired-listing-tests--while-listing (when (= listings 1) (dired-sort-other "-la"))
    (revert-buffer)
    (goto-char (point-min))
    (should (re-search-forward "\\.\\.$" nil t))))

(ert-deftest dired-listing-a-failed-revert-leaves-the-next-free ()
  (dired-listing-tests--while-listing (when (= listings 1) (signal 'quit nil))
    (should (eq 'quit (condition-case nil (revert-buffer) (quit 'quit))))
    (should-not dired--revert-state)
    (setq listing nil)
    (revert-buffer)
    (should (dired-goto-file file))))

(ert-deftest dired-listing-a-hook-that-fails-elsewhere-leaves-the-next-free ()
  (dired-listing-tests--while-listing nil
    (add-hook 'dired-after-readin-hook (lambda () (set-buffer "*scratch*") (error "Elsewhere")) nil t)
    (get-buffer-create "*scratch*")
    (should-error (revert-buffer))
    (with-current-buffer buffer
      (should-not dired--revert-state)
      (setq dired-after-readin-hook nil)
      (revert-buffer)
      (should (= listings 2)))))

(ert-deftest dired-listing-a-mark-made-as-the-directory-is-looked-at-is-refused ()
  ;; The marks are remembered by then: one more would be lost, so the
  ;; buffer is emptied, and with it claimed, before the call that can wait.
  (dired-listing-tests--while-listing nil
    (let ((look (symbol-function 'file-attributes)) sizes)
      (cl-letf (((symbol-function 'file-attributes)
                 (lambda (name &rest args)
                   (when (and dired--reverting (equal name (file-name-as-directory dir))) (push (buffer-size buffer) sizes))
                   (apply look name args))))
        (revert-buffer))
      (should sizes)
      (should (= 0 (car (last sizes)))))))

(ert-deftest dired-listing-a-hook-s-revert-runs-at-once ()
  (dired-listing-tests--while-listing nil
    (let (nested)
      (add-hook 'dired-after-readin-hook
                (lambda () (unless nested (setq nested t) (revert-buffer) (setq nested listings))) nil t)
      (revert-buffer)
      (should (= nested 2))
      (should (= listings 2)))))

(ert-deftest dired-listing-a-change-while-listing-makes-it-stale ()
  ;; The directory's time after the listing would hide the change for good.
  (let ((later (time-add nil 60)))
    (dired-listing-tests--while-listing (when (= listings 1) (set-file-times dir later))
      (revert-buffer)
      (should (dired-buffer-stale-p))
      (revert-buffer)
      (should-not (dired-buffer-stale-p)))))

;; `dired-goto-next-nontrivial-file' skipped `.' and `..' and stopped on the
;; blank line after them, where RET is an error.
(ert-deftest dired-empty-directory-starts-on-the-parent ()
  "In an empty directory's listing RET goes up, with `..' listed or not."
  (let ((dir (make-temp-file "dired-empty" t)))
    (unwind-protect
        (save-window-excursion
          (dolist (switches '("-al" "-Al"))
            (dired dir switches)
            (let ((empty (current-buffer)))
              (call-interactively (key-binding (kbd "RET") nil nil (point)))
              (should (file-equal-p default-directory (file-name-directory dir)))
              (kill-buffer)
              (kill-buffer empty))))
      (delete-directory dir t))))

;; The search for a first file is also how an entry is put into a listing:
;; stopping above an empty one's end put it into the parent's.
(ert-deftest dired-entry-added-to-an-empty-subdirectory-stays-in-it ()
  (let ((dir (file-name-as-directory (make-temp-file "dired-sub" t))))
    (unwind-protect
        (let ((new (expand-file-name "sub/created" dir)))
          (make-directory (expand-file-name "sub" dir))
          (with-current-buffer (dired-noselect dir "-lA")
            (dired-insert-subdir (expand-file-name "sub/" dir))
            (goto-char (point-min))
            (dired-create-empty-file new)
            (dired-build-subdir-alist)
            (should (dired-goto-file new))
            (kill-buffer)))
      (delete-directory dir t))))

;;;; A hidden subdirectory

(defun dired-listing-tests--marks (start command &optional hidden)
  "Call COMMAND from START in a listing of a, b and c, five files each.
HIDDEN is the one of them that is hidden, by default b, and is to stay so.
Return where point is left and what is marked, as (LINE . MARKS).
A mark, or point, on a line that does not show is an error."
  (ert-with-temp-directory root
    :suffix ""
    (dolist (sub '("a" "b" "c"))
      (make-directory (expand-file-name (concat sub "/2dir") root) t)
      (dolist (file '("1~" "#0#" "5"))
        (write-region "" nil (expand-file-name (concat sub "/" file) root) nil 'silent))
      (set-file-modes (expand-file-name (concat sub "/5") root) #o755)
      (make-symbolic-link "5" (expand-file-name (concat sub "/4link") root)))
    (save-window-excursion
      (let ((buffer (dired root "-Al")) (transient-mark-mode t) (inhibit-message t))
        (unwind-protect
            (progn
              (dolist (sub '("a" "b" "c")) (dired-insert-subdir (expand-file-name sub root)))
              (dired-goto-subdir (expand-file-name (or hidden "b") root))
              (dired-hide-subdir 1)
              (if start (dired-goto-file (expand-file-name start root)) (goto-char (point-min)))
              (funcall command)
              (should-not (dired--line-hidden-p))
              (should (dired-subdir-hidden-p (expand-file-name (or hidden "b") root)))
              (cons (dired-get-filename t t)
                    (save-excursion
                      (goto-char (point-min))
                      (cl-loop while (re-search-forward dired-re-mark nil t)
                               do (should-not (dired--line-hidden-p))
                               collect (concat (match-string 0) (dired-get-filename t t))))))
          (kill-buffer buffer))))))

(ert-deftest dired-no-key-marks-or-goes-to-a-line-that-does-not-show ()
  "A file of a hidden subdirectory could be flagged for deletion unseen."
  (cl-flet ((keys (command &rest args) (lambda () (apply command args))))
    (pcase-dolist
        (`(,command ,start . ,expected)
         `((,(keys #'dired-mark nil t) "a/5" "c/#0#" "*a/5")
           (,(keys #'dired-mark 2 t) "a/5" "c/1~" "*a/5" "*c/#0#")
           (,(keys #'dired-flag-file-deletion 2 t) "a/5" "c/1~" "Da/5" "Dc/#0#")
           (,(keys #'dired-mark -2 t) "c/1~" "a/5" "*a/5" "*c/#0#")
           (,(lambda ()
               (dired-toggle-marks)
               (dired-goto-file (expand-file-name "c/1~"))
               (dired-unmark 2 t)
               (dired-unmark-backward 1))
            nil "c/2dir" "*a" "*b" "*c" "*a/#0#" "*a/1~" "*a/2dir" "*a/4link" "*a/5" "*c/#0#" "*c/4link" "*c/5")
           (,(lambda () (dired-mark 1 t) (dired-goto-file (expand-file-name "c/#0#")) (dired-unmark-backward 1)) "a/5" "a/5")
           (,(lambda () (push-mark (pos-bol) t t) (dired-goto-file (expand-file-name "c/1~")) (dired-mark nil t))
            "a/5" "c/1~" "*a/5" "*c/#0#")
           (,#'dired-flag-backup-files nil nil "Da/1~" "Dc/1~")
           (,#'dired-flag-auto-save-files nil nil "Da/#0#" "Dc/#0#")
           (,(keys #'dired-flag-files-regexp "5") nil nil "Da/5" "Dc/5")
           (,(keys #'dired-mark-files-regexp "5") nil nil "*a/5" "*c/5")
           (,(keys #'dired-mark-directories nil) nil nil "*a" "*b" "*c" "*a/2dir" "*c/2dir")
           (,(keys #'dired-mark-symlinks nil) nil nil "*a/4link" "*c/4link")
           (,(keys #'dired-mark-executables nil) nil nil "*a/5" "*c/5")
           (,(lambda () (dired-goto-subdir (expand-file-name "b")) (dired-mark nil t)) nil nil)
           (,(lambda () (should (equal (length (dired-map-over-marks (dired-get-filename) 2)) 2))) "a/5" "c/1~")
           (,(keys #'dired-next-dirline 1) "a/2dir" "c/2dir")
           (,(keys #'dired-prev-dirline 1) "c/2dir" "a/2dir")))
      (ert-info ((format "%S from %s" command start))
        (should (equal (dired-listing-tests--marks start command) expected))))))

(ert-deftest dired-a-count-takes-the-files-there-are ()
  "A command run on the end of the buffer, for a file it lacks, failed there
and showed the hidden subdirectory again."
  (pcase-dolist (`(,start ,count ,hidden . ,files)
                 '(("a/5" 2 "b" "a/5" "c/#0#") ("b/5" 2 "c" "b/5") ("b/5" 1 "c" "b/5") ("c/4link" 9 "b" "c/4link" "c/5")
                   ("b" -9 "c" "a") ("a" -2 "c") (nil -1 "c") (nil 1 "c" "a") ("c/#0#" -1 "b" "a/5")))
    (ert-info ((format "%S from %s, %s hidden" count start hidden))
      (dired-listing-tests--marks
       start
       (lambda ()
         (let ((from (point)))
           (should (equal (nreverse (dired-map-over-marks (dired-get-filename t) count)) files))
           (goto-char from)
           (if files (dired-do-redisplay count)
             (should-error (dired-do-redisplay count) :type 'user-error)
             (cl-letf (((symbol-function 'dired-mark-pop-up) (lambda (&rest _) (ert-fail "Asked about no file"))))
               (should-error (dired-do-delete count) :type 'user-error)))))
       hidden)))
  (ert-with-temp-directory dir
    :suffix ""
    (with-current-buffer (dired-noselect dir "-Al")
      (unwind-protect
          (dolist (at (list (point-min) (point-max)))
            (dolist (count '(-1 2))
              (goto-char at)
              (should-not (dired-map-over-marks (dired-get-filename) count))
              (dired-mark count t)))
        (kill-buffer)))))

(ert-deftest dired-hidden-marks-are-passed-by-and-all-taken-away ()
  (should (equal (dired-listing-tests--marks
                  nil (lambda ()
                        (let ((toggle (lambda () (dired-goto-subdir (expand-file-name "b")) (dired-hide-subdir 1))))
                          (funcall toggle)
                          (dolist (file '("b/5" "c/5")) (dired-goto-file (expand-file-name file)) (dired-mark 1))
                          (funcall toggle)
                          (dired-goto-file (expand-file-name "a/5"))
                          (dired-next-marked-file 1)
                          (dired-unmark-all-marks)
                          (should-not (save-excursion (goto-char (point-min)) (re-search-forward dired-re-mark nil t))))))
                 '("c/5"))))

(ert-deftest dired-unmarking-backward-never-ends-on-the-heading ()
  (dolist (dired-movement-style '(nil bounded-files))
    (should (equal (dired-listing-tests--marks "a" (lambda () (dotimes (_ 2) (dired-unmark-backward 1)))) '("a")))))

(ert-deftest dired-parent-in-heading-is-the-whole-name ()
  (ert-with-temp-directory root
    :suffix ""
    (let ((empty (expand-file-name "a:b/empty/" root)))
      (make-directory empty t)
      (dolist (dired-hide-details-hide-absolute-location '(nil t))
        (with-current-buffer (dired-noselect empty)
          (unwind-protect
              (if dired-hide-details-hide-absolute-location (should-not (invisible-p (point)))
                (should (looking-at-p "a:b/empty:")))
            (kill-buffer)))))))

;;; dired-listing-tests.el ends here
