;;; romacs-working-tests.el --- The working thread -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>
(require 'ert)
(require 'romacs-working)

(defun romacs-working-tests--element (id)
  (seq-find (lambda (entry) (equal (nth 3 entry) (plist-get (romacs-working--element id) :start)))
            romacs-animate--elements))

(ert-deftest romacs-working-says-its-work-to-the-display ()
  (with-temp-buffer
    (insert (romacs-working-still 12 'idle) " running\n")
    (unwind-protect
        (progn
          (romacs-working-show 'test (current-buffer) (point-min) 12 'running)
          (should (equal (plist-get (romacs-working--element 'test) :kind)
                         '(working running 0 romacs-working-running 0)))
          ;; Progress steps the bead on.
          (romacs-working-advance 'test)
          (romacs-working-advance 'test)
          (should (equal (nth 4 (plist-get (romacs-working--element 'test) :kind)) 2))
          (should (romacs-animate--get 'test))
          ;; At rest nothing is registered with the display.
          (romacs-working-set 'test 'idle)
          (should-not (romacs-animate--get 'test))
          (romacs-working-advance 'test)
          (should (equal (nth 4 (plist-get (romacs-working--element 'test) :kind)) 2))
          ;; Waiting is still too: no clock runs while the user is asked.
          (romacs-working-set 'test 'waiting)
          (should-not (romacs-animate--get 'test))
          (romacs-working-set 'test 'running)
          (should (romacs-animate--get 'test)))
      (romacs-working-stop 'test))
    (should-not (romacs-working--element 'test))))

(ert-deftest romacs-working-paints-its-still-frame-in-place ()
  (with-temp-buffer
    (insert (propertize (concat (romacs-working-still 6 'idle) " rest\n") 'read-only t 'mine t))
    (set-buffer-modified-p nil)
    (let ((before (copy-marker 1)) (after (copy-marker 1 t)) (undo buffer-undo-list))
      (unwind-protect
          (progn
            (romacs-working-show 'paint (current-buffer) (point-min) 6 'failed)
            (should (string-prefix-p "⠤⠤⠀⠤⠤⠤ rest" (buffer-string)))
            (romacs-working-set 'paint 'waiting)
            (should (string-prefix-p "⠿⠿⠿⠿⠿⠿ rest" (buffer-string)))
            ;; In place: no marker moved, its other properties kept, no undo.
            (should (= before 1))
            (should (= after 1))
            (should (get-text-property 3 'mine))
            (should (eq (get-text-property 3 'face) 'romacs-working-waiting))
            (should (eq buffer-undo-list undo))
            (should-not (buffer-modified-p)))
        (romacs-working-stop 'paint)))))

(ert-deftest romacs-working-follows-its-callers-marker ()
  (with-temp-buffer
    (insert "before\n")
    (let ((start (copy-marker (point))))
      (insert (romacs-working-still 4 'idle) "\n")
      (unwind-protect
          (progn
            (romacs-working-show 'moving (current-buffer) start 4 'running)
            (goto-char (point-min))
            (insert "more\n")
            ;; The display reads the marker itself as it freezes a frame.
            (should (eq (plist-get (romacs-working--element 'moving) :start) start))
            (should (= start 13)))
        (romacs-working-stop 'moving))
      (should (marker-position start)))))

(ert-deftest romacs-working-ends-with-its-buffer ()
  (let ((buffer (generate-new-buffer "working")))
    (with-current-buffer buffer (insert (romacs-working-still 4 'idle) "\n"))
    (romacs-working-show 'killed buffer 1 4 'running)
    (kill-buffer buffer)
    (should-not (gethash 'killed romacs-working--threads))
    (should-not (romacs-animate--get 'killed))))

(ert-deftest romacs-working-forgets-finished-registrations ()
  (with-temp-buffer
    (insert (romacs-working-still 4 'idle) "\n")
    (let ((before kill-buffer-hook))
      (dotimes (i 5)
        (romacs-working-show i (current-buffer) (point-min) 4 'running)
        (romacs-working-stop i))
      (should (equal kill-buffer-hook before)))))

(ert-deftest romacs-working-turns-a-mark-to-what-it-is ()
  "A thread unwinds and is wound in steps, whatever is written above it;
then no timer runs.  A mark written over meanwhile is left as it is."
  (cl-letf (((symbol-function 'romacs-animate-motion-p) (lambda () t)) (romacs-working--turning nil) (romacs-working--turner nil))
    (with-temp-buffer
      (buffer-enable-undo)
      (insert (romacs-working-mark 4) "a\n" (romacs-working-mark 2 nil t) "b\n" (romacs-working-mark 4 nil t) "c\n")
      (set-buffer-modified-p nil)
      (let ((undo buffer-undo-list) (marks '((1 . 4) (7 . 2) (11 . 4))))
        (cl-flet ((wound () (mapcar (lambda (mark)
                                      (should (>= (next-single-property-change (car mark) 'romacs-film) (+ (car mark) (cdr mark))))
                                      (get (get-text-property (car mark) 'romacs-film) 'romacs-working-stage))
                                    marks)))
          (should (equal (wound) '(5 0 0)))
          (pcase-dolist (`(,start . ,cols) marks) (romacs-working-turn start cols))
          (should (equal (wound) '(0 5 5)))
          (romacs-working--turn-all)
          (should (equal (wound) '(1 4 4)))
          ;; The line above it is written anew, as a list does.
          (with-silent-modifications
            (let ((text (delete-and-extract-region 1 7))) (goto-char 1) (insert text)))
          (let ((inhibit-read-only t)) (with-silent-modifications (put-text-property 11 15 'romacs-film 'other)))
          (dotimes (_ 3) (romacs-working--turn-all))
          (should (timerp romacs-working--turner))
          (romacs-working--turn-all)
          (should (equal (wound) '(1 0 nil)))
          (should-not (or romacs-working--turner romacs-working--turning))
          (should-not (buffer-modified-p))
          (should (eq buffer-undo-list undo)))))))

(ert-deftest romacs-working-turns-marks-out-of-sight-and-past-an-error ()
  "A mark outside what its buffer is narrowed to turns as the others do, the
narrowing left; one that signals an error is given up, and the timer ends."
  (cl-letf (((symbol-function 'romacs-animate-motion-p) (lambda () t)) (romacs-working--turning nil) (romacs-working--turner nil)
            (film (symbol-function 'romacs-working--film)))
    (let ((buffers (mapcar #'generate-new-buffer '(" before" " after" " bad" " whole"))))
      (unwind-protect
          (cl-flet ((wound () (mapcar (lambda (buffer) (with-current-buffer buffer (save-restriction (widen) (get (get-text-property 3 'romacs-film) 'romacs-working-stage))))
                                      buffers)))
            (dolist (buffer buffers)
              (with-current-buffer buffer
                (insert "a\n" (romacs-working-mark (if (equal (buffer-name) " bad") 4 2) nil t) "b\nc\n")
                (romacs-working-turn 3 (if (equal (buffer-name) " bad") 4 2))))
            (with-current-buffer " before" (narrow-to-region 1 2))
            (with-current-buffer " after" (narrow-to-region 7 8))
            (cl-letf (((symbol-function 'romacs-working--film)
                       (lambda (cols stage) (if (= cols 4) (error "Bad film") (funcall film cols stage)))))
              (dotimes (_ 5) (romacs-working--turn-all)))
            (should (equal (wound) '(0 0 5 0)))
            (should-not (or romacs-working--turner romacs-working--turning))
            (should (equal (with-current-buffer " before" (list (point-min) (point-max))) '(1 2)))
            (should (equal (with-current-buffer " after" (list (point-min) (point-max))) '(7 8))))
        (when romacs-working--turner (cancel-timer romacs-working--turner))
        (mapc #'kill-buffer buffers)))))

(ert-deftest romacs-working-draws-no-film-until-a-mark-asks ()
  "Loading it, as mail does, draws none; a mark draws its own, once."
  (dolist (cols '(2 4))
    (dotimes (stage (length romacs-working--stages)) (put (romacs-working--film cols stage) 'romacs-film nil)))
  (let ((drawn nil) (define (symbol-function 'define-film)))
    (cl-letf (((symbol-function 'define-film) (lambda (name &rest props) (push name drawn) (apply define name props))))
      (load "romacs-working" nil t)
      (should-not drawn)
      (let ((film (get-text-property 0 'romacs-film (romacs-working-mark 2))))
        (romacs-working-mark 2)
        (should (equal drawn (list film)))
        (should (get film 'romacs-film))))))

(ert-deftest romacs-working-threads-go-round-in-step ()
  "At any stage a loop ends where it began, after as long as the thread takes
for it at every other: no mark jumps, and one that changes is the same thread."
  (dolist (cols '(2 4))
    (seq-doseq (stage romacs-working--stages)
      (let* ((frames (romacs-working--frames cols stage)) (long (/ (round (apply #'+ (mapcar #'car frames)) 1000) 1.0))
             (at (/ (* float-pi long) 2)))
        (cl-flet ((points (picture) (sort (mapcar (lambda (point) (mapcar (lambda (n) (round (* n 1000))) (butlast point)))
                                                  (apply #'append (mapcar #'cdr picture)))
                                          #'value<)))
          (should (memql long '(2.0 4.0)))
          (dolist (share '(0 2 5))
            (let ((later (+ at (/ (* at share) 10))))
              (should (equal (points (cdr (nth (/ (* share (length frames)) 10) frames)))
                             (points (romacs-working--picture cols stage (- later) later)))))))))))

(ert-deftest romacs-working-quiet-moves-slowly-in-all-its-ink ()
  "A quiet thread's work runs, so it moves, and no more than a few times a
second.  Quiet text is just far enough from some themes' cards, and less is not."
  (dolist (cols '(2 4))
    (let* ((frames (get (romacs-working--film cols 0) 'romacs-film)) (drawn (romacs-working--frames cols (aref romacs-working--stages 0))))
      (should (> (length (delete-dups (mapcar #'cdr (nthcdr 4 frames)))) 10))
      (dolist (frame drawn)
        (should (>= (car frame) 150))
        (should (seq-every-p (lambda (point) (= (nth 3 point) 1.0)) (cdadr frame)))))))

(ert-deftest romacs-working-still-frames-are-as-wide-as-asked ()
  (dolist (work '(idle running waiting failed))
    (dolist (cols '(1 2 3 9))
      (should (= (length (romacs-working-still cols work)) cols))
      (should (string-match-p (if (and (eq work 'running) (= cols 1)) "⣶" "[⠤⠿⣀]")
                              (romacs-working-still cols work))))))

(ert-deftest romacs-working-leaves-text-that-is-not-its-own ()
  (with-temp-buffer
    (insert "ab" (romacs-working-still 2 'idle) "\n")
    (unwind-protect
        (progn (romacs-working-show 'mixed (current-buffer) 1 4 'waiting)
               (should (string-prefix-p "ab⠿⠿" (buffer-string))))
      (romacs-working-stop 'mixed))))

(ert-deftest romacs-working-derives-once-and-keeps-user-colour-on-refresh ()
  (let* ((themes custom-enabled-themes)
         (classic romacs-classic-chrome)
         (face 'romacs-working-running)
         (calls 0)
         (count-call (lambda () (cl-incf calls))))
    (unwind-protect
        (progn
          (advice-add 'romacs-working--derive :before count-call)
          (load-theme 'rum t)
          (should (= calls 1))
          (set-face-attribute face nil :foreground "#123456")
          (romacs-chrome-refresh)
          (should (equal (face-foreground face) "#123456"))
          (romacs-classic-chrome 1)
          (should (equal (face-foreground face) "#123456")))
      (advice-remove 'romacs-working--derive count-call)
      (romacs-classic-chrome (if classic 1 -1))
      (disable-theme 'rum)
      (mapc #'enable-theme (reverse themes)))))

(defmacro romacs-working-tests--theme (palette faces &rest body)
  "BODY with the theme's PALETTE and FACES' foregrounds, alists, its
background near black."
  (declare (indent 2))
  `(cl-letf (((symbol-function 'romacs-theme-color) (lambda (slot &optional _) (alist-get slot ,palette)))
             ((symbol-function 'face-foreground) (lambda (face &rest _) (alist-get face ,faces)))
             ((symbol-function 'face-background) (lambda (&rest _) "#121212")))
     ,@body))

(ert-deftest romacs-working-running-never-takes-the-error-colour ()
  ;; A theme whose accent is its error red: running takes its cool colour.
  (romacs-working-tests--theme '((accent . "#d35f5f") (blue . "#d4605e") (cyan . "#5fafd7"))
      '((error . "#d35f5f") (warning . "#d7af5f"))
    (should (equal (romacs-working--running-colour) "#5fafd7")))
  ;; Omarchy matte black's palette: its yellow and orange are reds, its
  ;; amber is filed as green, its accent orange; running is no red.
  (let ((matte '((accent . "#e68e0d") (yellow . "#b91c1c") (orange . "#c63d3d") (green . "#ffc107")
                 (cyan . "#bebebe") (blue . "#e68e0d") (bright-yellow . "#b90a0a"))))
    (romacs-working-tests--theme matte '((error . "#d35f5f") (warning . "#d35f5f") (default . "#bebebe"))
      ;; Its grey: an amber would read as waiting.
      (should (equal (romacs-working--running-colour) "#bebebe"))))
  ;; Nothing stands off error: the foreground all the same, never the last
  ;; theme's colour.
  (romacs-working-tests--theme '((accent . "#d35f5f")) '((error . "#d35f5f") (link . "#d35f5f") (default . "#d45f5e"))
    (should (equal (romacs-working--running-colour) "#d45f5e"))))

(ert-deftest romacs-working-reads-any-form-of-colour ()
  (should (equal (romacs-color-hex "#abc123") "#abc123"))
  (should (equal (romacs-color-hex "#ffffff") "#ffffff"))
  (should-not (romacs-color-hex nil))
  ;; A name, as the frame resolves it; legible on a named background.
  (should (equal (romacs-color-hex "white") "#ffffff"))
  (should (stringp (romacs-color-legible "grey90" "white")))
  (should-not (romacs-color-legible "no-such-colour" "white"))
  ;; A launch with no faces or frame colours: #rrggbb still works, a
  ;; name or an omitted background is unknown, never an error.
  (cl-letf (((symbol-function 'face-background) nil) ((symbol-function 'color-values) nil))
    (should (stringp (romacs-color-legible "#808080" "#ffffff")))
    (should-not (romacs-color-legible "#808080"))
    (should-not (romacs-color-legible "grey90" "#ffffff"))))

(provide 'romacs-working-tests)
;;; romacs-working-tests.el ends here
