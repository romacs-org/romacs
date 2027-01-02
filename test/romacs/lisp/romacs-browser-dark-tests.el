;;; romacs-browser-dark-tests.el --- Native CDP dark mode tests  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Pure unit tests for effective dark-mode resolution, hooks, and bindings
;; plus real-CEF tests verifying `prefers-color-scheme' media queries and
;; `Emulation.setAutoDarkModeOverride' rendered pixel luminance.

;;; Code:

(require 'ert)
(require 'romacs-test-cef)
(require 'cl-lib)
(require 'romacs-browser-mode)
(require 'romacs-browser-show)

(defun romacs-browser-dark-tests--eval (page expr)
  "Evaluate JavaScript EXPR in PAGE and return its value."
  (plist-get (plist-get (romacs-browser-call page "Runtime.evaluate"
                                             (list :expression expr :returnByValue t) 10)
                        :result)
             :value))

(defun romacs-browser-dark-tests--prefers-dark (page)
  "Return non-nil if PAGE matches `(prefers-color-scheme: dark)'."
  (eq (romacs-browser-dark-tests--eval
       page "window.matchMedia('(prefers-color-scheme: dark)').matches")
      t))

(defun romacs-browser-dark-tests--png-mean-luma (png-file)
  "Decode PNG-FILE using stdlib Python and return mean luminance (0..255)."
  (let* ((script
          "import struct, sys, zlib
data = open(sys.argv[1], 'rb').read()
assert data[:8] == b'\\x89PNG\\r\\n\\x1a\\n'
pos, w, h, ct, idat = 8, 0, 0, 0, bytearray()
while pos < len(data):
    n = struct.unpack('>I', data[pos:pos+4])[0]
    kind = data[pos+4:pos+8]
    body = data[pos+8:pos+8+n]
    pos += 12 + n
    if kind == b'IHDR':
        w, h, bd, ct = struct.unpack('>IIBB', body[:10])
    elif kind == b'IDAT':
        idat.extend(body)
    elif kind == b'IEND':
        break
bpp = 4 if ct == 6 else 3
raw = zlib.decompress(bytes(idat))
stride = w * bpp
prev = bytearray(stride)
total, count = 0.0, 0
for y in range(h):
    ft = raw[y * (stride + 1)]
    row = bytearray(raw[y * (stride + 1) + 1 : (y + 1) * (stride + 1)])
    for i in range(stride):
        a = row[i - bpp] if i >= bpp else 0
        b = prev[i]
        c = prev[i - bpp] if i >= bpp else 0
        if ft == 1: row[i] = (row[i] + a) & 255
        elif ft == 2: row[i] = (row[i] + b) & 255
        elif ft == 3: row[i] = (row[i] + ((a + b) >> 1)) & 255
        elif ft == 4:
            p = a + b - c
            pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
            pr = a if pa <= pb and pa <= pc else (b if pb <= pc else c)
            row[i] = (row[i] + pr) & 255
    prev = row
    if y % 8 == 0:
        for x in range(0, w, 8):
            o = x * bpp
            total += 0.2126 * row[o] + 0.7152 * row[o + 1] + 0.0722 * row[o + 2]
            count += 1
print(f'{total / max(count, 1):.2f}')")
         (out (with-output-to-string
                (with-current-buffer standard-output
                  (unless (zerop (call-process "python3" nil t nil "-c" script png-file))
                    (error "Failed to decode PNG %s" png-file))))))
    (string-to-number (string-trim out))))

(defun romacs-browser-dark-tests--capture-luma (page dir name)
  "Capture a screenshot of PAGE into DIR/NAME and return its mean luminance."
  (let* ((res (romacs-browser-call page "Page.captureScreenshot" '(:format "png") 15))
         (b64 (plist-get res :data))
         (file (expand-file-name name dir)))
    (should (stringp b64))
    (let ((coding-system-for-write 'binary))
      (write-region (base64-decode-string b64) nil file nil 'silent))
    (romacs-browser-dark-tests--png-mean-luma file)))

(defmacro romacs-browser-dark-tests--with-cef (&rest body)
  "Run BODY with a fresh real-CEF helper and temp directory `dir'."
  (declare (indent 0))
  `(let* ((helper (romacs-test-cef-helper))
          (dir (make-temp-file "romacs-dark-test" t))
          (romacs-browser-helper-program helper)
          (romacs-browser-cef-path (list (romacs-test-cef-directory)))
          (romacs-browser-adblock-lists nil)
          (romacs-browser-adblock--sent nil)
          (romacs-browser-dark-mode 'theme))
     (romacs-test-cef-required)
     (romacs-browser-shutdown)
     (unwind-protect
         (progn ,@body)
       (romacs-browser-shutdown)
       (romacs--browser-dispatch)
       (delete-directory dir t))))

(ert-deftest romacs-browser-dark-pure-logic-and-binding ()
  "Effective dark-mode resolution, theme hook, and C-c C-d binding work."
  (should (eq (lookup-key romacs-browser-mode-map (kbd "C-c C-d"))
              'romacs-browser-toggle-dark-mode))
  (should (memq #'romacs-browser-dark--on-theme enable-theme-functions))
  (with-temp-buffer
    (let ((romacs-browser-dark-mode t))
      (should (romacs-browser-dark--effective-p)))
    (let ((romacs-browser-dark-mode nil))
      (should-not (romacs-browser-dark--effective-p)))
    (let ((romacs-browser-dark-mode 'theme))
      (cl-letf (((symbol-function 'frame-parameter) (lambda (_f _p) 'dark)))
        (should (romacs-browser-dark--effective-p))
        (setq-local romacs-browser--dark-mode-override 'light)
        (should-not (romacs-browser-dark--effective-p)))
      (setq-local romacs-browser--dark-mode-override nil)
      (cl-letf (((symbol-function 'frame-parameter) (lambda (_f _p) 'light)))
        (should-not (romacs-browser-dark--effective-p))
        (setq-local romacs-browser--dark-mode-override 'dark)
        (should (romacs-browser-dark--effective-p)))))
  ;; Global prefix toggle flips global option regardless of opposite buffer override.
  (with-temp-buffer
    (let ((romacs-browser-dark-mode t)
          (last-msg nil))
      (setq-local romacs-browser--dark-mode-override 'light)
      (cl-letf (((symbol-function 'romacs-browser--page) (lambda () 1))
                ((symbol-function 'romacs-browser-dark--apply-all) #'ignore)
                ((symbol-function 'message) (lambda (_fmt text) (setq last-msg text))))
        (romacs-browser-toggle-dark-mode '(4)))
      (should-not romacs-browser-dark-mode)
      (should-not romacs-browser--dark-mode-override)
      (should (eq (get-text-property 0 'face last-msg) 'romacs-browser-dark-badge)))))

(defun romacs-browser-dark-tests--own (page)
  "Register this buffer as a browser showing PAGE without starting CEF."
  (setq-local major-mode 'romacs-browser-mode)
  (romacs-browser-own-page page (current-buffer)))

(ert-deftest romacs-browser-dark-rechecks-pages-during-a-theme-update ()
  "Release one page and replace the next while the first call waits.
Only the remaining page should receive both overrides."
  (let ((romacs-browser--buffers (make-hash-table))
        (romacs-browser-dark-mode 'theme)
        (first (generate-new-buffer " *first*"))
        (next (generate-new-buffer " *next*"))
        (sent nil))
    (unwind-protect
        (with-temp-buffer
          (with-current-buffer first (romacs-browser-dark-tests--own 1))
          (with-current-buffer next (romacs-browser-dark-tests--own 2))
          (romacs-browser-dark-tests--own 3)
          (cl-letf (((symbol-function 'romacs-browser-status) (lambda () '(:running t)))
                    ((symbol-function 'romacs-browser-page-state) (lambda (_) '(:url "about:blank")))
                    ((symbol-function 'romacs-browser-call)
                     (lambda (page method &rest _)
                       (push (list page method) sent)
                       (when (and (= page 1) (equal method "Emulation.setEmulatedMedia"))
                         (romacs-browser-own-page 1 nil)
                         (romacs-browser-own-page 4 next)))))
            (romacs-browser-dark--on-theme 'modus-vivendi))
          (should (equal (nreverse sent)
                         '((1 "Emulation.setEmulatedMedia")
                           (3 "Emulation.setEmulatedMedia")
                           (3 "Emulation.setAutoDarkModeOverride"))))
          (should-not (buffer-local-value 'romacs-browser-dark--applied first))
          (should-not (buffer-local-value 'romacs-browser-dark--applied next))
          (should (equal romacs-browser-dark--applied (cons 3 (romacs-browser-dark--effective-p)))))
      (kill-buffer first)
      (kill-buffer next))))

(ert-deftest romacs-browser-dark-rechecks-scheme-after-each-reply ()
  "A changed override stops the old push and prevents stale credit."
  (dolist (change-at '(1 2))
    (with-temp-buffer
      (let ((romacs-browser--buffers (make-hash-table))
            (romacs-browser-dark-mode t)
            (calls 0))
        (romacs-browser-dark-tests--own 1)
        (cl-letf (((symbol-function 'romacs-browser-status) (lambda () '(:running t)))
                  ((symbol-function 'romacs-browser-page-state) (lambda (_) '(:url "about:blank")))
                  ((symbol-function 'romacs-browser-call)
                   (lambda (&rest _)
                     (when (= (cl-incf calls) change-at)
                       (setq romacs-browser--dark-mode-override 'light)))))
          (romacs-browser-dark--apply-all)
          (should (= calls change-at))
          (should-not romacs-browser-dark--applied))))))

(ert-deftest romacs-browser-dark-a-failed-push-is-tried-again ()
  "Dark mode counts as applied once both calls succeeded, whatever they
return: a page's next state repeats a failed push, and no other."
  (with-temp-buffer
    (let ((romacs-browser--buffers (make-hash-table))
          (romacs-browser-dark-mode t) (failing "Emulation.setEmulatedMedia") (sent nil))
      (romacs-browser-dark-tests--own 1)
      (cl-letf (((symbol-function 'romacs-browser-status) (lambda () '(:running t)))
                ((symbol-function 'romacs-browser-page-state) (lambda (_) '(:url "about:blank")))
                ((symbol-function 'romacs-browser-call)
                 (lambda (_page method &rest _)
                   (push method sent)
                   (when (equal method failing) (error "Page asks"))
                   nil)))
        (cl-flet ((state ()
                    (setq sent nil)
                    (romacs-browser-dark--on-event 1 'state nil)
                    (length sent)))
          (should (= (state) 1))
          (setq failing "Emulation.setAutoDarkModeOverride")
          (should (= (state) 2))
          (should-not romacs-browser-dark--applied)
          (setq failing nil)
          (should (= (state) 2))
          (should (= (state) 0)))))))

(ert-deftest romacs-browser-waits-on-no-page-while-events-are-delivered ()
  "A batch of events reaches every page before the ad blocker's badge or
dark mode calls one, even when a hook parks amid them, and its events of
one page make one call of each, dark mode's forced if any forces it."
  (let ((buffer (generate-new-buffer "*web*")) (romacs-browser--buffers (make-hash-table))
        (romacs-browser-event-handlers `((prompt . ,(lambda (&rest _) (sleep-for 0.02)))))
        (events '((1 load-finished) (2 prompt) (1 load-finished) (1 state) (2 prompt)))
        (romacs-browser--due nil) (seen nil))
    (unwind-protect
        (with-current-buffer buffer
          (romacs-browser-dark-tests--own 1)
          (setq romacs-browser-dark--applied (cons 1 (romacs-browser-dark--effective-p)))
          (add-hook 'romacs-browser-page-functions #'romacs-browser-dark--on-event nil t)
          (add-hook 'romacs-browser-page-functions #'romacs-browser-adblock--on-event nil t)
          (cl-letf (((symbol-function 'romacs-browser--take-events) (lambda () events))
                    ((symbol-function 'romacs-browser-status) (lambda () '(:running t)))
                    ((symbol-function 'romacs-browser-page-state) (lambda (_) '(:url "about:blank")))
                    ((symbol-function 'romacs-browser-call)
                     (lambda (_page method &rest _) (push (cons method romacs-browser--dispatching) seen) nil)))
            (should (romacs--browser-dispatch))
            (sleep-for 0.02)
            (should (equal (sort (copy-sequence seen))
                           '(("Emulation.setAutoDarkModeOverride") ("Emulation.setEmulatedMedia") ("Romacs.adblock.status"))))
            (let ((romacs-browser--dispatching t))
              (romacs-browser-dark--on-event 1 'load-finished nil))
            (kill-buffer buffer)
            (setq events '((2 state)))
            (romacs--browser-dispatch)
            (should (length= seen 3))
            (should-not romacs-browser--due)))
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(ert-deftest romacs-browser-dark-reaches-a-loaded-page-when-shown ()
  "Showing an agent's page that already loaded sends it dark mode, though
no event of its comes."
  (let ((buffer (generate-new-buffer "*agent page*")) (romacs-browser--buffers (make-hash-table))
        (romacs-browser-dark-mode t) (romacs-browser--due nil) (sent nil))
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-display-buffer-beside) (lambda (&rest _) (selected-window)))
                  ((symbol-function 'romacs-browser-view-attach) #'romacs-browser-dark-tests--own)
                  ((symbol-function 'romacs-browser--sync-views) #'ignore)
                  ((symbol-function 'romacs-browser-status) (lambda () '(:running t)))
                  ((symbol-function 'romacs-browser-page-state) (lambda (_) '(:url "about:blank" :title "Page")))
                  ((symbol-function 'romacs-browser-call) (lambda (_page method &rest _) (push method sent) nil)))
          (with-current-buffer buffer (setq romacs-browser-page 1))
          (romacs-browser-show-page-in-buffer buffer)
          (should (member "Emulation.setAutoDarkModeOverride" sent))
          (should-not romacs-browser--due))
      (with-current-buffer buffer (setq romacs-browser-page nil))
      (kill-buffer buffer))))

(ert-deftest romacs-browser-dispatched-hook-runs-after-events-only ()
  "The hook runs once a batch delivered an event, not after an empty one,
so a hook function that dispatches again ends."
  (let ((events '((1 state))) (runs 0) (romacs-browser--buffers (make-hash-table))
        (romacs-browser-event-handlers nil) (romacs-browser-page-functions nil))
    (cl-letf (((symbol-function 'romacs-browser--take-events) (lambda () (prog1 events (setq events nil)))))
      (let ((romacs-browser-dispatched-hook
             (list (lambda () (when (< (setq runs (1+ runs)) 5) (romacs--browser-dispatch))))))
        (should (romacs--browser-dispatch))
        (should (= runs 1))
        (should-not (romacs--browser-dispatch))
        (should (= runs 1))))))

(ert-deftest romacs-browser-quit-amid-a-batch-loses-no-other-event ()
  "C-g while one event is delivered, or while one page is waited on, gives
up that alone: the other pages' events and calls follow, no new one needed."
  (let ((events '((3 prompt) (1 load-finished) (2 load-finished))) (romacs-browser--buffers (make-hash-table))
        (romacs-browser-event-handlers `((prompt . ,(lambda (&rest _) (signal 'quit nil)))))
        (romacs-browser-page-functions (list #'romacs-browser-adblock--on-event))
        (romacs-browser--due nil) (asked nil) (buffers nil))
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-browser--take-events) (lambda () (prog1 events (setq events nil))))
                  ((symbol-function 'romacs-browser-call)
                   (lambda (page &rest _) (push page asked) (when (eql page 1) (signal 'quit nil)))))
          (dolist (page '(1 2))
            (push (generate-new-buffer "*web*") buffers)
            (puthash page (car buffers) romacs-browser--buffers)
            (with-current-buffer (car buffers) (setq romacs-browser-page page)))
          (should (eq 'quit (condition-case nil (romacs--browser-dispatch) (quit 'quit))))
          (dotimes (_ 3) (condition-case nil (sleep-for 0.05) (quit nil)))
          (should (equal asked '(2 1))))
      (mapc #'kill-buffer buffers))))

(ert-deftest romacs-browser-due-calls-leave-the-rest-to-a-newer-batch ()
  "A batch that starts while one page is waited on has the next page's
call wait for its own end."
  (let ((romacs-browser--dispatching nil) (seen nil)
        (one (generate-new-buffer "*one*")) (two (generate-new-buffer "*two*")))
    (unwind-protect
        (let* ((call (lambda (_) (push (current-buffer) seen)
                       (when (eq (current-buffer) one) (setq romacs-browser--dispatching t))))
               (romacs-browser--due (list (list (cons one call)) (list (cons two call)))))
          (romacs-browser--run-due)
          (should (equal seen (list one)))
          (setq romacs-browser--dispatching nil)
          (romacs-browser--run-due)
          (should (equal seen (list two one))))
      (kill-buffer one)
      (kill-buffer two))))

(ert-deftest romacs-browser-dark-media-query-toggle-and-customize-cef ()
  "CDP prefers-color-scheme follows open, toggle, navigation, and defcustom."
  (romacs-browser-dark-tests--with-cef
    (let* ((f1 (expand-file-name "one.html" dir))
           (f2 (expand-file-name "two.html" dir))
           (u1 (concat "file://" f1))
           (u2 (concat "file://" f2))
           (romacs-browser-dark-mode t))
      (write-region "<!doctype html><title>One</title><p>One</p>" nil f1 nil 'silent)
      (write-region "<!doctype html><title>Two</title><p>Two</p>" nil f2 nil 'silent)
      (let* ((buf (romacs-browser-make-buffer u1))
             (page (buffer-local-value 'romacs-browser-page buf)))
        (unwind-protect
            (with-current-buffer buf
              (romacs-browser-wait-load page 30)
              (romacs--browser-dispatch)
              (should (romacs-browser-dark-tests--prefers-dark page))
              ;; Buffer-local toggle off -> light.
              (romacs-browser-toggle-dark-mode)
              (should-not (romacs-browser-dark-tests--prefers-dark page))
              ;; Survives navigation to a new document.
              (romacs-browser-navigate page u2)
              (romacs-browser-wait-load page 30)
              (romacs--browser-dispatch)
              (should-not (romacs-browser-dark-tests--prefers-dark page))
              ;; Buffer-local toggle back on -> dark.
              (romacs-browser-toggle-dark-mode)
              (should (romacs-browser-dark-tests--prefers-dark page))
              ;; Global toggle (prefix arg) switches off globally and clears override.
              (romacs-browser-toggle-dark-mode '(4))
              (should-not romacs-browser-dark-mode)
              (should-not (romacs-browser-dark-tests--prefers-dark page))
              ;; Customize setter updates live buffer immediately.
              (customize-set-variable 'romacs-browser-dark-mode t)
              (should (romacs-browser-dark-tests--prefers-dark page))
              (cl-letf (((symbol-function 'frame-parameter) (lambda (_f _p) 'light)))
                (customize-set-variable 'romacs-browser-dark-mode 'theme)
                (should-not (romacs-browser-dark-tests--prefers-dark page)))
              (cl-letf (((symbol-function 'frame-parameter) (lambda (_f _p) 'dark)))
                (romacs-browser-dark--on-theme 'modus-vivendi)
                (should (romacs-browser-dark-tests--prefers-dark page))))
          (when (buffer-live-p buf) (kill-buffer buf)))))))

(ert-deftest romacs-browser-dark-auto-dark-pixel-luminance-cef ()
  "Emulation.setAutoDarkModeOverride visibly darkens a plain white page."
  (romacs-browser-dark-tests--with-cef
    (let* ((file (expand-file-name "white.html" dir))
           (url (concat "file://" file))
           (romacs-browser-dark-mode nil))
      (write-region
       "<!doctype html><html><head><title>White</title><style>html,body{margin:0;width:100%;height:100%;background:#ffffff;color:#000000;}</style></head><body><h1>Bright White Page</h1></body></html>"
       nil file nil 'silent)
      (let* ((buf (romacs-browser-make-buffer url))
             (page (buffer-local-value 'romacs-browser-page buf)))
        (unwind-protect
            (with-current-buffer buf
              (romacs-browser-wait-load page 30)
              (romacs--browser-dispatch)
              (let ((light-luma (romacs-browser-dark-tests--capture-luma page dir "light.png")))
                (should (> light-luma 200.0))
                (romacs-browser-toggle-dark-mode)
                (sleep-for 0.1)
                (let ((dark-luma (romacs-browser-dark-tests--capture-luma page dir "dark.png")))
                  (should (< dark-luma 80.0))
                  (should (> (- light-luma dark-luma) 150.0)))))
          (when (buffer-live-p buf) (kill-buffer buf)))))))

(provide 'romacs-browser-dark-tests)
;;; romacs-browser-dark-tests.el ends here
