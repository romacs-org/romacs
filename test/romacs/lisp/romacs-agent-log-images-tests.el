;;; romacs-agent-log-images-tests.el --- An agent chat's image links -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>
(require 'ert)
(require 'cl-lib)
(require 'romacs-agent-log-images)
(require 'romacs-attach)

;; Import the chat fixture without selecting the other file's tests.
(let ((load-path (cons (file-name-directory load-file-name) load-path)))
  (cl-letf (((symbol-function 'ert-set-test) #'ignore))
    (require 'romacs-agent-log-tests)))

(defconst romacs-agent-log-images-tests--png
  (base64-decode-string
   "iVBORw0KGgoAAAANSUhEUgAAAEAAAAAwEAIAAAB+uTcLAAAAy0lEQVR42u3awQ2DMBAFUXv9j3YPlEIp1JbcQ4eBA0XMgXkVIFk7XgR92/b9OJogqdXO60M/xnulVj//HgAmtboTAEqt5gSAnACYBwDzEoalpmsoyQTBTBDMN2HYMwFf+jHeyzsAZoJgXsIwEwQzQbAME4QyQTATBHMLgpkgmJ8kYanZf04AxwTBvIRhrqEwEwQzQTATBHMCYN4BMBMEM0EwEwR7EuR/QRgTBMswQSi3IFhqmiCSWxDMT5IwJwDmAcB8D4C5hsJMEOwGbYVxvuYzGUwAAAAASUVORK5CYII=")
  "A PNG, 64 by 48 pixels.")

(defmacro romacs-agent-log-images-tests--with (&rest body)
  "BODY with `dir' a fresh directory and `shot' a PNG in it; images shown,
their sizes read as a window system's host reads them (a batch session
reads none)."
  (declare (indent 0))
  `(let* ((dir (file-name-as-directory (make-temp-file "romacs-images-" t)))
          (shot (expand-file-name "shot.png" dir)))
     (unwind-protect
         (progn
           (let ((coding-system-for-write 'binary))
             (write-region romacs-agent-log-images-tests--png nil shot nil 'silent))
           (cl-letf (((symbol-function 'display-images-p) #'always)
                     ((symbol-function 'romacs-image-header-size)
                      (lambda (file) (and (file-exists-p file) '(64 . 48)))))
             ,@body))
       (delete-directory dir t))))

(ert-deftest romacs-agent-log-images-link-is-markdown ()
  ;; A link names the file where it is; a name with a space goes in
  ;; angle brackets, and every link reads back as the file it names.
  (should (equal (romacs-agent-log-images-link "/p/Screenshots/a.png") "[image](/p/Screenshots/a.png)"))
  (should (equal (romacs-agent-log-images-link "/p/a b.JPG") "[image](</p/a b.JPG>)"))
  (should (equal (romacs-agent-log-images-link "/p/notes.org") "[file](/p/notes.org)"))
  (let ((text (concat "see " (romacs-agent-log-images-link "/p/a b.png") " and [x](/q/c.webp), not (/r/d.png) "
                      "[t](/s/e.txt) [u](/s/f.png")))
    (should (equal (mapcar #'cl-third (romacs-agent-log-images-links text)) '("/p/a b.png" "/q/c.webp")))))

(ert-deftest romacs-agent-log-images-a-message-shows-its-images ()
  ;; A sent message keeps its text; a link shows as its file's name, and
  ;; its image's rows, slices of one image, go under it.  A link to no
  ;; image keeps its text and draws nothing.
  (romacs-agent-log-images-tests--with
    (let* ((text (format "look [image](%s) and [image](%smissing.png)" shot dir))
           (shown (romacs-agent-log-images-message text)))
      (should (equal (substring-no-properties (car shown)) text))
      (should (equal (get-text-property 5 'display (car shown)) (romacs-agent-log-images--label "shot.png")))
      (should-not (get-text-property (string-search "[image](/" text 10) 'display (car shown)))
      (let* ((rows (split-string (cdr shown) "\n"))
             (slices (mapcar (lambda (row) (get-text-property 0 'display row)) rows)))
        (should (= (length rows) (min romacs-agent-log-image-lines (max 1 (floor 48 (default-line-height))))))
        (should (cl-every (lambda (slice) (eq (car (car slice)) 'slice)) slices))
        (should (equal (plist-get (cdr (cadr (car slices))) :file) shot))))
    (should-not (cdr (romacs-agent-log-images-message "no image here")))))

;; Defect: a picture kept the size it was first drawn at, so that a split
;; window cut it.
(ert-deftest romacs-agent-log-images-a-message-s-images-fit-the-window-as-it-is-resized ()
  (romacs-agent-log-images-tests--with
    (romacs-agent-log-tests--with
      (let ((columns 100))
        (cl-letf (((symbol-function 'romacs-image-header-size) (lambda (file) (and (file-exists-p file) '(4000 . 400))))
                  ((symbol-function 'romacs-agent-log-fit-width) (lambda () columns)))
          (cl-flet ((widths ()
                      ;; Each row's, and that the message's box is under it.
                      (let ((at (point-min)) (found nil))
                        (while (setq at (text-property-not-all at (point-max) 'romacs-agent-log-images nil))
                          (when-let* ((slice (car-safe (car-safe (get-text-property at 'display)))) ((eq slice 'slice)))
                            (should (plist-get (cdr (get-text-property at 'romacs-block)) :pad))
                            (should (eql (get-text-property at 'romacs-agent-log-turn) 1))
                            (push (nth 3 (car (get-text-property at 'display))) found))
                          (setq at (next-single-char-property-change at 'display)))
                        (delete-dups found))))
            (draw :type 'input :text (format "look [image](%s)" shot) :request 1)
            (draw :type 'delta :text "Seen.")
            (let ((wide (widths)) (text (buffer-string)))
              (should wide)
              ;; Its size is kept: the file may be gone since.
              (delete-file shot)
              (setq columns 40)
              (romacs-agent-log-fit-again)
              (should (<= (apply #'max (widths)) (romacs-agent-log-images--width 40)))
              (setq columns 100)
              (romacs-agent-log-fit-again)
              (should (equal (widths) wide))
              (should (equal (buffer-string) text)))))))))

(ert-deftest romacs-agent-log-images-go-side-by-side-while-they-fit ()
  ;; Images go side by side within the width, the next group under them.
  (let ((images (list (cons 100 '("a")) (cons 100 '("b")) (cons 100 '("c")))))
    (should (equal (mapcar #'length (romacs-agent-log-images--pack images 220)) '(2 1)))
    (should (equal (mapcar #'length (romacs-agent-log-images--pack images 1000)) '(3)))
    (should (equal (mapcar #'length (romacs-agent-log-images--pack images 50)) '(1 1 1)))))

(ert-deftest romacs-agent-log-images-a-margin-only-beside-one-height ()
  ;; Images of one height side by side are set off from the text by a
  ;; margin; beside a taller one, none, which would cut through it.
  (romacs-agent-log-images-tests--with
    (cl-flet ((margins (images)
                (let ((text (romacs-agent-log-images--stack images 1000)) (found nil))
                  (dotimes (i (length text))
                    (when-let* ((spec (cadr (get-text-property i 'display text))))
                      (when (eq (car-safe spec) 'image) (push (cdr (plist-get (cdr spec) :margin)) found))))
                  (delete-dups found))))
      (should (equal (margins (list (list 40 3 shot) (list 30 3 shot))) (list romacs-agent-log-images--margin)))
      (should (equal (margins (list (list 40 3 shot) (list 30 5 shot))) '(0))))))

(ert-deftest romacs-agent-log-images-the-composer-numbers-its-links ()
  ;; An overlay stays while its link and number do, as text is typed after
  ;; it; a new number, as an image put in before it gives, is drawn.
  (with-temp-buffer
    (insert "[image](/s.png)")
    (let ((mark (list (point-min) (point-max) "/s.png")))
      (romacs-agent-log-images-composer (list (append mark '(1))))
      (let ((overlay (car romacs-agent-log-images--composer)))
        (insert " why")
        (romacs-agent-log-images-composer (list (append mark '(1))))
        (should (eq (car romacs-agent-log-images--composer) overlay)))
      (romacs-agent-log-images-composer (list (append mark '(2))))
      (should (equal (overlay-get (car romacs-agent-log-images--composer) 'display)
                     (romacs-agent-log-images--mark-text 2)))
      (should (equal (overlays-in (point-min) (point-max)) romacs-agent-log-images--composer))
      (should (equal (buffer-string) "[image](/s.png) why"))
      (romacs-agent-log-images-composer nil)
      (should-not (overlays-in (point-min) (point-max))))))

(defmacro romacs-agent-log-images-tests--native (offers text images &rest body)
  "BODY with mocks of the native clipboard primitives: offers OFFERS, text
TEXT and IMAGES, an alist of MIME to bytes; `asked' lists the MIME types
read, newest first."
  (declare (indent 3))
  `(let ((asked nil))
     (cl-letf (((symbol-function 'romacs--clipboard-offers) (lambda () ,offers))
               ((symbol-function 'romacs--clipboard-text) (lambda () ,text))
               ((symbol-function 'romacs--clipboard-image)
                (lambda (mime) (push mime asked) (cdr (assoc mime ,images)))))
       (ignore asked)
       ,@body)))

(defun romacs-agent-log-images-tests--read (type)
  "The completions of one clipboard read as TYPE, oldest first: none
before it returns, then exactly one."
  (let ((results nil) (deadline (+ (float-time) 20)))
    (romacs-attach-clipboard-file type (lambda (file) (push file results)))
    (should-not results)
    (while (and (null results) (< (float-time) deadline))
      (accept-process-output nil 0.05))
    (accept-process-output nil 0.05)
    (nreverse results)))

(defmacro romacs-agent-log-images-tests--clipboard (&rest body)
  "BODY with a native clipboard offering `shot''s bytes as PNG, the save
directory `saved' under `dir', and `done' the file it gave, read by `take'."
  (declare (indent 0))
  `(romacs-agent-log-images-tests--with
     (let* ((saved (expand-file-name "Screenshots/" dir))
            (romacs-attach-save-directory saved))
       (make-directory saved)
       (romacs-agent-log-images-tests--native '("image/png") nil
           (list (cons "image/png" romacs-agent-log-images-tests--png))
         (cl-flet ((take ()
                     (let ((results (romacs-agent-log-images-tests--read "image/png")))
                       (should (= (length results) 1))
                       (car results))))
           ,@body)))))

(ert-deftest romacs-agent-log-images-the-clipboard-s-screenshot-is-its-file ()
  ;; An image copied as it was saved is the saved file: nothing is copied.
  (romacs-agent-log-images-tests--clipboard
    (let ((older (expand-file-name "screenshot-1.png" saved))
          (same (expand-file-name "screenshot-2.png" saved)))
      (with-temp-file older (insert "an older one"))
      (copy-file shot same)
      (should (equal (take) same))
      (should (equal (directory-files saved nil "\\`[^.]") '("screenshot-1.png" "screenshot-2.png")))
      (should-not (directory-files (romacs-attach-staging-directory) nil "\\`clipboard-")))))

(ert-deftest romacs-agent-log-images-a-clipboard-image-of-no-file-is-saved-once ()
  ;; An image no recent file has is saved once in the save directory,
  ;; named by the time; the next take of it is that file.
  (romacs-agent-log-images-tests--clipboard
    (let ((file (take)))
      (should (string-prefix-p (expand-file-name "clipboard-" saved) file))
      (should (string-suffix-p ".png" file))
      (should (equal (with-temp-buffer (set-buffer-multibyte nil) (insert-file-contents-literally file) (buffer-string))
                     romacs-agent-log-images-tests--png))
      (should (equal (take) file))
      (should (= (length (directory-files saved nil "\\`[^.]")) 1))
      (should-not (directory-files (romacs-attach-staging-directory) nil "\\`clipboard-")))))

(ert-deftest romacs-agent-log-images-clipboard-select-type ()
  (should-not (romacs-attach--select-clipboard-image-type '("text/plain" "text/plain;charset=utf-8" "UTF8_STRING")))
  (should (equal (romacs-attach--select-clipboard-image-type '("text/html" "image/jpeg" "image/png"))
                 "image/png"))
  (should (equal (romacs-attach--select-clipboard-image-type '("text/plain" "image/webp" "image/jpeg"))
                 "image/webp"))
  (should (equal (romacs-attach--select-clipboard-image-type
                  '("image/" "image/;x=1" "image/png extra" "image/bad/sub" nil "image/svg+xml;charset=utf-8"))
                 "image/svg+xml;charset=utf-8"))
  (should (equal (romacs-attach--image-extension "image/svg+xml;charset=utf-8") ".svg"))
  (should (equal (romacs-attach--image-extension "image/jpeg;quality=90") ".jpg")))

(ert-deftest romacs-agent-log-images-clipboard-policy ()
  ;; Pure: nonempty text wins a mixed offer, else PNG, else the first image.
  (let ((mixed '("text/plain;charset=utf-8" "image/tiff" "image/png")))
    (should-not (romacs-attach--clipboard-image-policy mixed "ordinary text"))
    (should (equal (romacs-attach--clipboard-image-policy mixed "") "image/png"))
    (should (equal (romacs-attach--clipboard-image-policy mixed nil) "image/png")))
  (should (equal (romacs-attach--clipboard-image-policy '("image/jpeg;q=90" "image/webp") nil)
                 "image/jpeg;q=90"))
  (should-not (romacs-attach--clipboard-image-policy '("text/plain" "UTF8_STRING") nil))
  (should-not (romacs-attach--clipboard-image-policy nil nil)))

(ert-deftest romacs-agent-log-images-clipboard-image-type-native ()
  (romacs-agent-log-images-tests--native '("text/plain" "image/jpeg" "image/png") "words" nil
    (should-not (romacs-attach-clipboard-image-type)))
  (romacs-agent-log-images-tests--native '("text/plain" "image/jpeg" "image/png") "" nil
    (should (equal (romacs-attach-clipboard-image-type) "image/png")))
  ;; A TIFF-only offer is read as offered; AppKit converts when it offers PNG.
  (romacs-agent-log-images-tests--native '("image/tiff") nil nil
    (should (equal (romacs-attach-clipboard-image-type) "image/tiff")))
  (romacs-agent-log-images-tests--native '("image/svg+xml;charset=utf-8") nil nil
    (should (equal (romacs-attach-clipboard-image-type) "image/svg+xml;charset=utf-8")))
  ;; Text alone: its text is not even read.
  (let ((read nil))
    (romacs-agent-log-images-tests--native '("text/plain" "UTF8_STRING") (progn (setq read t) "x") nil
      (should-not (romacs-attach-clipboard-image-type))
      (should-not read)))
  ;; A clipboard that fails, as `romacs--clipboard-text' does, offers nothing.
  (cl-letf (((symbol-function 'romacs--clipboard-offers)
             (lambda () (error "Native clipboard is unavailable"))))
    (should-not (romacs-attach-clipboard-image-type)))
  ;; A Wayland fallback reader can lose focus after listing the offers.
  (dolist (offers '(("image/png") ("text/html" "image/png")
                    ("text/plainish" "image/png") ("text/uri-list" "image/png")))
    (let ((read nil))
      (romacs-agent-log-images-tests--native offers (setq read t) nil
        (should (equal (romacs-attach-clipboard-image-type) "image/png"))
        (should-not read))))
  (romacs-agent-log-images-tests--native '("text/plain;charset=utf-8" "image/png") "words" nil
    (should-not (romacs-attach-clipboard-image-type)))
  ;; If text was offered, a failed read must not turn a yank into an attachment.
  (romacs-agent-log-images-tests--native '("text/plain" "image/png") (error "Clipboard timeout") nil
    (should-not (romacs-attach-clipboard-image-type))))

(ert-deftest romacs-agent-log-images-clipboard-read-failures ()
  ;; Each failure calls back once with nil and leaves no staged file.
  (romacs-agent-log-images-tests--with
    (let ((romacs-attach-save-directory (expand-file-name "saved" dir)))
      (dolist (case `((nil . "image/png")
                      ((("image/png" . "")) . "image/png")
                      ((("image/png" . ,(string-to-multibyte "\x89PNG"))) . "image/png")
                      ((("image/png" . ,(string ?é))) . "image/png")
                      (nil . "text/plain") (nil . "image/") (nil . nil)))
        (romacs-agent-log-images-tests--native '("image/png") nil (car case)
          (should (equal (romacs-agent-log-images-tests--read (cdr case)) '(nil)))))
      (cl-letf (((symbol-function 'romacs--clipboard-image) (lambda (_) (error "Clipboard timeout"))))
        (should (equal (romacs-agent-log-images-tests--read "image/png") '(nil))))
      (should-not (directory-files (romacs-attach-staging-directory) nil "\\`clipboard-"))
      (should-not (file-exists-p romacs-attach-save-directory)))))

(ert-deftest romacs-agent-log-images-clipboard-reads-offered-type ()
  ;; A non-PNG offer, parameters and all, is read as offered and saved
  ;; with its extension; no shell command reads the clipboard.
  (romacs-agent-log-images-tests--with
    (let ((romacs-attach-save-directory (expand-file-name "saved/" dir))
          (jpeg (unibyte-string #xff #xd8 #xff #xe0 0 #x10)))
      (romacs-agent-log-images-tests--native '("text/plain" "image/jpeg;q=90") ""
          (list (cons "image/jpeg;q=90" jpeg))
        (let* ((type (romacs-attach-clipboard-image-type))
               (given (progn (should (equal type "image/jpeg;q=90"))
                             (car (romacs-agent-log-images-tests--read type)))))
          (should (equal asked '("image/jpeg;q=90")))
          (should (string-suffix-p ".jpg" given))
          (should (equal (with-temp-buffer (set-buffer-multibyte nil)
                                           (insert-file-contents-literally given) (buffer-string))
                         jpeg)))))))

(provide 'romacs-agent-log-images-tests)
;;; romacs-agent-log-images-tests.el ends here
