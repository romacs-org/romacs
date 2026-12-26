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
then no timer runs, and no marker is left for the buffer to keep up.  A
mark written over meanwhile is left as it is."
  (cl-letf (((symbol-function 'romacs-animate-motion-p) #'always) ((symbol-function 'romacs-animate-seen-p) #'always) (romacs-working--turning nil) (romacs-working--turner nil))
    (with-temp-buffer
      (buffer-enable-undo)
      (insert (romacs-working-mark 4) "a\n" (romacs-working-mark 2 nil t) "b\n" (romacs-working-mark 4 nil t) "c\n")
      (set-buffer-modified-p nil)
      (let ((undo buffer-undo-list) (marks '((1 . 4) (7 . 2) (11 . 4))) (ends nil))
        (cl-flet ((wound () (mapcar (lambda (mark)
                                      (should (>= (next-single-property-change (car mark) 'romacs-film) (+ (car mark) (cdr mark))))
                                      (get (get-text-property (car mark) 'romacs-film) 'romacs-working-stage))
                                    marks)))
          (should (equal (wound) '(4 0 0)))
          (pcase-dolist (`(,start . ,cols) marks) (romacs-working-turn start cols))
          (setq ends (mapcar #'car romacs-working--turning))
          ;; The first step is there with what is written beside the mark.
          (should (equal (wound) '(1 3 3)))
          ;; The line above it is written anew, as a list does.
          (with-silent-modifications
            (let ((text (delete-and-extract-region 1 7))) (goto-char 1) (insert text)))
          (let ((inhibit-read-only t)) (with-silent-modifications (put-text-property 11 15 'romacs-film 'other)))
          (dotimes (_ 2) (romacs-working--turn-all))
          (should (timerp romacs-working--turner))
          (romacs-working--turn-all)
          (should (equal (wound) '(1 0 nil)))
          (should-not (or romacs-working--turner romacs-working--turning))
          (should (equal (mapcar #'marker-buffer ends) '(nil nil nil)))
          (should-not (buffer-modified-p))
          (should (eq buffer-undo-list undo)))))))

(ert-deftest romacs-working-turns-marks-past-a-narrowing-and-an-error ()
  "A mark outside what its buffer is narrowed to turns as the others do, the
narrowing left; one that signals an error is given up, and the timer ends."
  (cl-letf (((symbol-function 'romacs-animate-motion-p) #'always) ((symbol-function 'romacs-animate-seen-p) #'always) (romacs-working--turning nil) (romacs-working--turner nil)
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
            (should (equal (wound) '(0 0 3 0)))
            (should-not (or romacs-working--turner romacs-working--turning))
            (should (equal (with-current-buffer " before" (list (point-min) (point-max))) '(1 2)))
            (should (equal (with-current-buffer " after" (list (point-min) (point-max))) '(7 8))))
        (when romacs-working--turner (cancel-timer romacs-working--turner))
        (mapc #'kill-buffer buffers)))))

(ert-deftest romacs-working-takes-no-step-that-nobody-sees ()
  "A mark scrolled out, in a buffer no window shows or in a frame without
focus is what it is, with no timer and no change."
  (let ((romacs-working--turning nil) (romacs-working--turner nil) (romacs-working--heard nil) (focused t))
    (cl-letf (((symbol-function 'romacs-animate-motion-p) #'always)
              ((symbol-function 'romacs-animate--focused-p) (lambda () focused))
              ;; Batch draws no window, and gives none an end.
              ((symbol-function 'window-end) (lambda (&rest _) 40)))
      (with-temp-buffer
        (insert (romacs-working-mark 2) " a\n" (make-string 400 ?\n) (romacs-working-mark 2 'bold))
        (cl-flet ((steps (at)
                    (prog1 (list (romacs-working-heard at 2) (progn (romacs-working-turn at 2) romacs-working--turning))
                      (should (eq (null romacs-working--turner) (null romacs-working--turning))))))
          (let ((last (- (point-max) 2)))
            (should (equal (steps 1) '(nil nil)))
            (save-window-excursion
              (switch-to-buffer (current-buffer) t t)
              (should (equal (steps last) '(nil nil)))
              (setq focused nil)
              (should (equal (steps 1) '(nil nil)))
              (setq focused t)
              (should (pcase (steps 1) (`(,heard (,_)) heard)))))
          (cancel-timer romacs-working--turner))))))

;; A chat writes a worker's line anew at any time, and closes.
(ert-deftest romacs-working-heard-gives-each-mark-its-own-face-back ()
  (let ((romacs-working--heard nil) (romacs-working--news-time 0) (gone (generate-new-buffer " gone")) (markers nil))
    (cl-letf (((symbol-function 'run-at-time) #'ignore) ((symbol-function 'romacs-animate-motion-p) #'always) ((symbol-function 'romacs-animate-seen-p) #'always))
      (with-current-buffer gone (insert (romacs-working-mark 2)) (romacs-working-heard 1 2))
      (kill-buffer gone)
      (with-temp-buffer
        (insert (romacs-working-mark 2 'bold) " a\n" (romacs-working-mark 4) " b\n" (romacs-working-mark 2 nil t))
        (dolist (mark '((1 . 2) (1 . 2) (6 . 4) (13 . 2))) (romacs-working-heard (car mark) (cdr mark)))
        (cl-flet ((faces () (mapcar (lambda (at) (get-text-property at 'face)) '(1 2 3 6 9 13))))
          (should (equal (faces) '(romacs-working-news romacs-working-news nil romacs-working-news romacs-working-news romacs-working-running)))
          (delete-region 6 10) (goto-char 6) (insert (romacs-working-mark 4 'italic))
          (goto-char 1) (insert "> ")
          (narrow-to-region 8 14)
          (setq markers (mapcan (lambda (mark) (list (car mark) (cadr mark))) romacs-working--heard))
          (romacs-working--unhear)
          (widen)
          ;; What was put before a mark meanwhile is none of it.
          (should-not (text-property-not-all 1 3 'face nil))
          (delete-region 1 3)
          (should (equal (faces) '(bold bold nil italic italic romacs-working-running)))
          (should-not (or romacs-working--heard (seq-some #'marker-buffer markers))))))))

;; One timer serves them all.
(ert-deftest romacs-working-heard-gives-each-mark-its-whole-time ()
  (let ((romacs-working--heard nil) (now 0.0) (timers nil))
    (cl-letf (((symbol-function 'romacs-animate-motion-p) #'always) ((symbol-function 'romacs-animate-seen-p) #'always)
              ((symbol-function 'float-time) (lambda (&rest _) now))
              ((symbol-function 'run-at-time) (lambda (after _repeat fn) (push (cons (+ now after) fn) timers))))
      (with-temp-buffer
        (dotimes (_ 3) (insert (romacs-working-mark 2) "\n"))
        (let ((time romacs-working--news-time) (bright nil))
          (dotimes (i 3)
            (setq now (* i 0.3 time))
            (romacs-working-heard (1+ (* 3 i)) 2)
            (should (= (length timers) 1)))
          (while timers
            (pcase-let ((`(,due . ,fn) (pop timers)))
              (setq now due)
              (funcall fn)
              (should-not (cdr timers))
              (push (cl-loop for i below 3 collect (eq (get-text-property (1+ (* 3 i)) 'face) 'romacs-working-news)) bright)))
          (should (equal (nreverse bright) '((nil t t) (nil nil t) (nil nil nil))))
          (should-not romacs-working--heard))))))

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
      (let* ((frames (romacs-working--frames cols stage)) (long (/ (round (apply #'+ (mapcar #'car frames)) 1000) 1.0)))
        (cl-flet ((points (picture) (sort (mapcar (lambda (point) (mapcar (lambda (n) (round (* n 1000))) point))
                                                  (apply #'append (mapcar #'cdr picture)))
                                          #'value<)))
          (should (memql long '(2.0 4.0)))
          (dolist (share '(0 2 5))
            (should (equal (points (cdr (nth (/ (* share (length frames)) 10) frames)))
                           (points (romacs-working--picture cols stage (* long (+ 1 (/ share 10.0)))))))))))))

(ert-deftest romacs-working-at-work-keeps-its-shape ()
  "In every picture of its loop the eight is whole, and only its light moves:
one that turns shrinks a lobe to a tail for half the time."
  (dolist (cols '(2 4))
    (let ((frames (mapcar #'cdr (romacs-working--frames cols 1.0))))
      (cl-flet ((shape (picture) (delete-dups (sort (mapcar (lambda (point) (mapcar (lambda (n) (round (* n 1000))) (seq-take point 2)))
                                                            (apply #'append (mapcar #'cdr picture)))
                                                    #'value<))))
        (dolist (frame frames)
          (should (equal (shape frame) (shape (car frames))))))
      (should (= (length (delete-dups (copy-sequence frames))) (length frames))))))

(ert-deftest romacs-working-quiet-moves-slowly-and-is-seen ()
  "A quiet thread's work runs, so it moves, and no more than a few times a
second.  In less of its colour than this it is lost on some light themes' cards."
  (dolist (cols '(2 4))
    (let* ((frames (get (romacs-working--film cols 0) 'romacs-film)) (drawn (romacs-working--frames cols (aref romacs-working--stages 0))))
      (should (> (length (delete-dups (mapcar #'cdr (nthcdr 4 frames)))) 10))
      (dolist (frame drawn)
        (should (>= (car frame) 150))
        (should (seq-every-p (lambda (point) (>= (nth 3 point) 0.7)) (cdadr frame)))))))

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
