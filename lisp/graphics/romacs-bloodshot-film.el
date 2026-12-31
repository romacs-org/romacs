;;; romacs-bloodshot-film.el --- Build and run trusted films  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Every operation runs code, including parameter inspection.  A film
;; is a demo symbol, an absolute executable, or the .blood entry point
;; of a previously built example.  Only the build command compiles it.

;;; Code:

(require 'romacs-bloodshot)
(require 'pp)

(defcustom romacs-bloodshot-checkout nil
  "Absolute directory of a trusted, set-up Bloodshot source checkout.
Building runs its scripts/bloodshot and may replace target/NAME.
Only needed for .blood files."
  :type '(choice (const nil) directory)
  :group 'romacs-media)

(defun romacs-bloodshot--checkout ()
  (unless (and romacs-bloodshot-checkout
               (file-name-absolute-p romacs-bloodshot-checkout)
               (not (file-remote-p romacs-bloodshot-checkout)))
    (user-error "Set romacs-bloodshot-checkout to a trusted local checkout"))
  (file-name-as-directory (expand-file-name romacs-bloodshot-checkout)))

(defun romacs-bloodshot--example (source root)
  "Return the unique target of SOURCE in ROOT's examples tree."
  (when (find-buffer-visiting source #'buffer-modified-p)
    (user-error "Save %s before building or running it" source))
  (let* ((examples (expand-file-name "src/examples/" root))
         (relative (file-relative-name source examples))
         (case-fold-search nil))
    (unless (and (file-in-directory-p source examples)
                 (string-match
                  "\\`[^/]+/\\([a-zA-Z0-9_-]+\\)\\(?:\\.blood\\|/main\\.blood\\)\\'" relative))
      (user-error "Choose src/examples/GROUP/NAME.blood or GROUP/NAME/main.blood"))
    (let ((name (match-string 1 relative)))
      ;; Both layouts share target/NAME, even across groups.
      (dolist (group (directory-files examples t directory-files-no-dot-files-regexp))
        (dolist (suffix '(".blood" "/main.blood"))
          (let ((file (expand-file-name (concat name suffix) group)))
            (when (and (file-regular-p file) (not (equal file source)))
              (user-error "Another example uses target/%s: %s" name file)))))
      (expand-file-name (concat "target/" name) root))))

(defun romacs-bloodshot--executable (file)
  (unless (and (file-regular-p file) (file-executable-p file))
    (user-error "Missing executable %s" file))
  file)

;;;###autoload
(defun romacs-bloodshot-build (source &optional done)
  "Compile saved SOURCE with the trusted `romacs-bloodshot-checkout'.
Choose src/examples/GROUP/NAME.blood or GROUP/NAME/main.blood.
Return a job with :source and, on success, the executable as :result.
DONE receives the completed job unless cancelled."
  (interactive (list (read-file-name "Build trusted example: " nil buffer-file-name t)))
  (let* ((file (romacs-video--source source))
         (default-directory (romacs-bloodshot--checkout))
         (target (romacs-bloodshot--example file default-directory))
         (script (romacs-bloodshot--executable (expand-file-name "scripts/bloodshot")))
         (job (romacs-video--job nil script done)))
    (setf (plist-get job :source) file)
    (romacs-video--run
     job (list "build" (file-relative-name file default-directory))
     (lambda (_)
       (romacs-video--finish job (romacs-bloodshot--executable target))))))

(put 'romacs-bloodshot-build 'romacs-lint-cost '(process . "builds a film asynchronously"))

(defun romacs-bloodshot--read-film ()
  (pcase (completing-read "Run trusted film: " '("celadon" "copper_relay" "File") nil t)
    ("celadon" 'celadon)
    ("copper_relay" 'copper_relay)
    (_ (read-file-name "Trusted executable or built .blood example: " nil nil t))))

(defun romacs-bloodshot--read-settings ()
  (let (settings edit)
    (while (not (string-empty-p
                 (setq edit (read-string "Film parameter NAME=VALUE (RET to finish): "))))
      (unless (string-match "\\`\\([^=]+\\)=\\(.*\\)\\'" edit)
        (user-error "Expected NAME=VALUE"))
      (push (cons (match-string 1 edit) (match-string 2 edit)) settings))
    (nreverse settings)))

(defun romacs-bloodshot--setting (pair)
  (unless (and (consp pair) (stringp (car pair)) (stringp (cdr pair))
               (not (string-empty-p (car pair))) (not (string-match-p "=" (car pair))))
    (user-error "Expected a pair of film parameter name and value strings"))
  (list "--set" (concat (car pair) "=" (cdr pair))))

(defun romacs-bloodshot--film-program (film)
  (cond
   ((memq film '(celadon copper_relay)) (romacs-bloodshot--program))
   ((and (stringp film) (file-name-absolute-p film))
    (let ((file (romacs-video--source film)))
      (romacs-bloodshot--executable
       (if (string-suffix-p ".blood" file)
           (let ((target (romacs-bloodshot--example file (romacs-bloodshot--checkout))))
             (when (file-newer-than-file-p file target)
               (user-error "Run romacs-bloodshot-build on %s before running it" file))
             target)
         file))))
   (t (user-error "Choose a demo or an absolute path to a trusted film"))))

(defun romacs-bloodshot--film-job (film settings output done)
  (let* ((program (romacs-bloodshot--film-program film))
         (directory (file-name-directory program))
         (args (append (when (symbolp film) (list "demo" (symbol-name film)))
                       (mapcan #'romacs-bloodshot--setting settings))))
    ;; Upstream films resolve their assets from the parent of target/.
    (append (romacs-video--job output program done)
            (list :arguments args :directory
                  (if (string-suffix-p "/target/" directory)
                      (expand-file-name "../" directory)
                    directory)))))

(defun romacs-bloodshot--run-film (job args success)
  (let ((default-directory (plist-get job :directory)))
    (romacs-video--run job (append (plist-get job :arguments) args) success)))

(put 'romacs-bloodshot--run-film 'romacs-lint-cost '(process . "runs a film asynchronously"))

(defun romacs-bloodshot--film-query (film settings done option &optional accept)
  (let ((job (append (romacs-bloodshot--film-job film settings nil done)
                     (when accept (list :accept-exit accept)))))
    (romacs-bloodshot--run-film
     job (list option "--json")
     (lambda (data)
       (romacs-video--finish job (romacs-bloodshot--json data))))))

(defun romacs-bloodshot--show-report (job)
  (when (eq 'done (plist-get job :status))
    (pp-display-expression (plist-get job :result) "*Bloodshot film*")))

;;;###autoload
(defun romacs-bloodshot-params (film &optional settings done)
  "Run trusted FILM to inspect its parameters with SETTINGS applied.
FILM is the symbol celadon or copper_relay, an absolute executable
path, or a built .blood example as in `romacs-bloodshot-build'.
A source runs its existing target.  Build again after editing.
SETTINGS is an ordered alist of strings, e.g. ((\"glaze\" . \"0.4\")).
Return a job with the report plist as :result.  DONE receives the
finished job unless cancelled."
  (interactive (list (romacs-bloodshot--read-film) (romacs-bloodshot--read-settings)
                     #'romacs-bloodshot--show-report))
  (romacs-bloodshot--film-query film settings done "--params"))

(put 'romacs-bloodshot-params 'romacs-lint-cost '(process . "queries film parameters"))

(defun romacs-bloodshot--findings-p (code data)
  ;; A verifier finding and a command failure both exit with status 1.
  (and (= code 1)
       (eq :false (plist-get (ignore-errors (romacs-bloodshot--json data)) :clean))))

;;;###autoload
(defun romacs-bloodshot-verify (film &optional settings done)
  "Run trusted FILM's verifier and return a job with its report plist.
A completed report with :clean set to :false contains findings.
FILM, SETTINGS and DONE are as in `romacs-bloodshot-params'."
  (interactive (list (romacs-bloodshot--read-film) (romacs-bloodshot--read-settings)
                     #'romacs-bloodshot--show-report))
  (romacs-bloodshot--film-query film settings done "--lint" #'romacs-bloodshot--findings-p))

(put 'romacs-bloodshot-verify 'romacs-lint-cost '(process . "runs the film verifier"))

(defun romacs-bloodshot--film-export (job option &optional args)
  (let ((file (romacs-bloodshot--stage job)))
    (romacs-bloodshot--run-film
     job (append (list option file) args)
     (lambda (_) (romacs-video--publish job file)))))

;;;###autoload
(defun romacs-bloodshot-film-still (film frame output &optional settings done)
  "Run trusted FILM to save zero-based FRAME as a new PNG OUTPUT.
The job returns the saved path as :result, with the film's frame
rate in :rate and its length in :total-frames.
FILM, SETTINGS and DONE are as in `romacs-bloodshot-params'."
  (interactive (list (romacs-bloodshot--read-film) (read-number "Frame: " 0)
                     (read-file-name "New PNG: ") (romacs-bloodshot--read-settings)))
  (unless (natnump frame) (user-error "Choose a nonnegative integer frame"))
  (let* ((path (romacs-video--output output ".png"))
         (job (append (romacs-bloodshot--film-job film settings path done)
                      (list :rate nil :total-frames nil))))
    ;; --at silently clamps.  Layout gives the extent even for a film
    ;; with verifier findings that the author needs to see.
    (romacs-bloodshot--run-film
     job '("--dump-layout" "f0" "--json")
     (lambda (data)
       (let* ((timeline (plist-get (romacs-bloodshot--json data) :timeline))
              (frames (plist-get timeline :total_frames)))
         (unless (and (integerp frames) (< frame frames))
           (error "Cannot select frame %d in a film of %S frames" frame frames))
         (setf (plist-get job :rate) (plist-get timeline :fps)
               (plist-get job :total-frames) frames)
         (romacs-bloodshot--film-export
          job "--still" (list "--at" (format "f%d" frame) "--match-render")))))))

(put 'romacs-bloodshot-film-still 'romacs-lint-cost '(process . "renders a film frame"))

;;;###autoload
(defun romacs-bloodshot-film-render (film output &optional settings done)
  "Run trusted FILM to render a new MP4 OUTPUT at the film's native settings.
Return a job with the saved path as :result.
FILM, SETTINGS and DONE are as in `romacs-bloodshot-params'."
  (interactive (list (romacs-bloodshot--read-film) (read-file-name "New MP4: ")
                     (romacs-bloodshot--read-settings)))
  (let ((path (romacs-video--output output ".mp4")))
    (romacs-bloodshot--film-export
     (romacs-bloodshot--film-job film settings path done) "--render")))

(put 'romacs-bloodshot-film-render 'romacs-lint-cost '(process . "renders the film"))

(provide 'romacs-bloodshot-film)
;;; romacs-bloodshot-film.el ends here
