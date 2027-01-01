;;; romacs-browser-desktop-tests.el --- Browser handover tests  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'romacs-browser-mode-tests)
(require 'romacs-browser-show)
(require 'warm-restart)

(defun romacs-browser-desktop-tests--record (buffer)
  "Capture BUFFER through its registered handler."
  (let ((entry (seq-find (lambda (item) (eq buffer (plist-get item :buffer)))
                         (plist-get (warm-restart-plan) :buffers))))
    (should (eq (plist-get entry :strategy) 'handler))
    (warm-restart--record entry (list 0))))

(defun romacs-browser-desktop-tests--restore (record)
  "Apply RECORD passively and return its buffer, or nil on an explicit decline."
  (let ((buffers (make-hash-table :test #'equal)))
    (should-not (warm-restart--restore-one record nil buffers))
    (let ((buffer (gethash (plist-get record :id) buffers 'missing)))
      (should-not (eq buffer 'missing))
      (when buffer
        (should (eq (buffer-local-value 'major-mode buffer) 'romacs-browser-mode)))
      buffer)))

(ert-deftest romacs-browser-desktop-latest-page ()
  "A navigation newer than the last delivered event owns the saved URL."
  (romacs-browser-tests--with-stub
    (let* ((url "https://example.org/latest?q=a@b#part")
           (buffer (romacs-browser-make-buffer "http://localhost:8000/first"))
           (page (buffer-local-value 'romacs-browser-page buffer)))
      (unwind-protect
          (progn
            (romacs-browser-wait-load page 10)
            (romacs--browser-dispatch)
            (romacs-browser-navigate page url)
            (romacs-browser-wait-load page 10)
            (should (equal (plist-get (romacs-browser-desktop-tests--record buffer) :misc)
                           (list :url url))))
        (kill-buffer buffer)))))

(defun romacs-browser-desktop-tests--saved (url)
  "Make a desktop record of a page at URL and end its buffer."
  (let ((buffer (romacs-browser-make-buffer url)))
    (unwind-protect (romacs-browser-desktop-tests--record buffer)
      (kill-buffer buffer))))

(ert-deftest romacs-browser-desktop-activate-once ()
  "Leave the selected window alone and open a visible page just once."
  (romacs-browser-tests--with-stub
    (save-window-excursion
      (delete-other-windows)
      (let* ((warm-restart-activate-functions nil)
             (selected (selected-window))
             (window (split-window-below))
             (url "http://localhost:8000/shown")
             (record (romacs-browser-desktop-tests--saved url))
             (buffer (romacs-browser-desktop-tests--restore record)))
        (unwind-protect
            (progn
              (set-window-buffer window buffer)
              (romacs--run-window-change-functions)
              (should-not (buffer-local-value 'romacs-browser-page buffer))
              (should-not (warm-restart--activate))
              (with-current-buffer buffer
                (let ((page romacs-browser-page))
                  (should page)
                  (should (equal (plist-get (romacs-browser-wait-load page 10) :url) url))
                  (should (eq romacs-browser--owner window))
                  (should-not (nth 4 romacs-browser--view))
                  (should (eq (selected-window) selected))
                  (set-window-buffer window (window-buffer selected))
                  (romacs--run-window-change-functions)
                  (set-window-buffer window buffer)
                  (romacs--run-window-change-functions)
                  (should (eq page romacs-browser-page))
                  (should-not (member (format "focus %d 1" page) (romacs-browser-tests--lines log))))))
          (kill-buffer buffer))))))

(ert-deftest romacs-browser-desktop-hidden-twice ()
  "Save an unopened buffer through another restart and load it on first display."
  (romacs-browser-tests--with-stub
    (save-window-excursion
      (let* ((warm-restart-activate-functions nil)
             (url "https://example.org/repeated")
             (first (romacs-browser-desktop-tests--saved url))
             (hidden (romacs-browser-desktop-tests--restore first))
             (second (unwind-protect
                         (progn
                           (should-not (warm-restart--activate))
                           (should-not (buffer-local-value 'romacs-browser-page hidden))
                           (romacs-browser-desktop-tests--record hidden))
                       (kill-buffer hidden)))
             (buffer (romacs-browser-desktop-tests--restore second)))
        (unwind-protect
            (progn
              (should (equal (plist-get first :misc) (plist-get second :misc)))
              (should-not (warm-restart--activate))
              (should-not (buffer-local-value 'romacs-browser-page buffer))
              (romacs--run-window-change-functions)
              (switch-to-buffer buffer)
              (romacs--run-window-change-functions)
              (should romacs-browser-page)
              (should (equal (plist-get (romacs-browser-wait-load romacs-browser-page 10) :url) url))
              (should (nth 4 romacs-browser--view)))
          (kill-buffer buffer))))))

(ert-deftest romacs-browser-desktop-declines ()
  "Decline invalid or credentialed URLs at both boundaries, without text rescue."
  (romacs-browser-tests--with-stub
    (let* ((warm-restart-activate-functions nil)
           (record (romacs-browser-desktop-tests--saved "https://example.org/")))
      (dolist (url (list nil "" "file:///tmp/x" "http:///" "javascript:void(0)" "data:text/html,hi"
                         "https://:42/" "https://a@b/" "https://user:pass@example.org/"
                         "http://user%40name@example.org" "https://example.org/a\nnext"
                         "https://example.org\\path" (propertize "https://example.org/" 'romacs-secret t)))
        (with-temp-buffer
          (romacs-browser-mode)
          (setq romacs-browser--pending-url url)
          (should-not (funcall desktop-save-buffer nil)))
        (should-not (romacs-browser-desktop-tests--restore
                     (plist-put (copy-sequence record) :misc (list :url url)))))
      (let ((romacs-browser-restore-pages nil))
        (with-temp-buffer (romacs-browser-mode) (should-not desktop-save-buffer))
        (should-not (romacs-browser-desktop-tests--restore record)))
      (should-not warm-restart-activate-functions))))

(ert-deftest romacs-browser-desktop-credentials-in-title ()
  "An address echoed as a page title must not put credentials in the record."
  (romacs-browser-tests--with-stub
    (dolist (url '("https://user:sentinel@example.org/"
                   "https://example.org/callback#access_token=sentinel"
                   "https://example.org/?q=1&password=sentinel"))
      (let ((buffer (romacs-browser-make-buffer url)))
        (unwind-protect
            (progn
              (romacs-browser-wait-load (buffer-local-value 'romacs-browser-page buffer) 10)
              (romacs--browser-dispatch)
              (let ((record (romacs-browser-desktop-tests--record buffer)))
                (should-not (string-match-p "sentinel" (plist-get record :name)))
                (should-not (plist-get record :misc))))
          (kill-buffer buffer))))))

(ert-deftest romacs-browser-desktop-synchronous-failure ()
  "A surface failure retires the partial page.  Only explicit reload retries."
  (romacs-browser-tests--with-stub
    (save-window-excursion
      (let* ((warm-restart-activate-functions nil)
             (url "https://example.org/retry")
             (record (romacs-browser-desktop-tests--saved url))
             (buffer (romacs-browser-desktop-tests--restore record))
             (close-view (symbol-function 'romacs-browser-view-close))
             failed owner)
        (unwind-protect
            (progn
              (switch-to-buffer buffer)
              (cl-letf (((symbol-function 'romacs-browser--bind-surface)
                         (lambda (page) (setq failed page) (error "Surface unavailable")))
                        ((symbol-function 'romacs-browser-view-close)
                         (lambda ()
                           (setq owner (romacs-browser-page-buffer failed))
                           (funcall close-view))))
                (should-not (warm-restart--activate)))
              (should failed)
              (should (eq owner buffer))
              (should-not (romacs-browser-page-buffer failed))
              (should (romacs-browser--released-page-p failed))
              (should (equal romacs-browser--pending-url url))
              (should (romacs-browser-tests--until
                       (lambda () (eq (gethash failed romacs-browser--buffers 'absent) 'absent))))
              (romacs--run-window-change-functions)
              (should-not romacs-browser-page)
              (should (string-match-p "Surface unavailable.*g tries again" (buffer-string)))
              (should (equal (plist-get (romacs-browser-desktop-tests--record buffer) :misc)
                             (plist-get record :misc)))
              (romacs-browser-reload)
              (should (eq (current-buffer) buffer))
              (should (equal (plist-get (romacs-browser-wait-load romacs-browser-page 10) :url) url)))
          (kill-buffer buffer))))))

(ert-deftest romacs-browser-desktop-manual-open-is-the-only-try ()
  "A page opened by hand before its window is noticed is not opened again."
  (romacs-browser-tests--with-stub
    (save-window-excursion
      (let* ((warm-restart-activate-functions nil) (tries 0)
             (record (romacs-browser-desktop-tests--saved "https://example.org/once"))
             (buffer (romacs-browser-desktop-tests--restore record)))
        (unwind-protect
            (cl-letf (((symbol-function 'romacs-browser--bind-surface)
                       (lambda (_page) (cl-incf tries) (error "Surface unavailable"))))
              (should-not (warm-restart--activate))
              (switch-to-buffer buffer)
              (romacs-browser-reload)
              (should (= tries 1))
              (romacs--run-window-change-functions)
              (should (= tries 1))
              (should (string-match-p "Surface unavailable.*g tries again" (buffer-string))))
          (kill-buffer buffer))))))

(ert-deftest romacs-browser-desktop-attached-pages ()
  "A popup or an agent page shown beside its opener stays out of the desktop."
  (romacs-browser-tests--with-stub
    (save-window-excursion
      (delete-other-windows)
      (let* ((romacs-browser-popup-action '((popup . background)))
             (url "https://example.org/attached")
             (opener (romacs-browser-make-buffer url))
             (page (buffer-local-value 'romacs-browser-page opener))
             (agent (generate-new-buffer " *agent*"))
             popup)
        (unwind-protect
            (progn
              (romacs-browser-wait-load page 10)
              (setq popup (romacs-browser-tests--popup page "Stub.popup"))
              (should popup)
              (should-not (buffer-local-value 'desktop-save-buffer popup))
              (romacs-browser-wait-load (romacs-browser-open-page url agent) 10)
              (set-window-buffer (split-window-below) agent)
              (should (romacs-browser-show-page-in-buffer agent))
              (should-not (buffer-local-value 'desktop-save-buffer agent))
              (should (buffer-local-value 'desktop-save-buffer opener)))
          (when (buffer-live-p popup) (kill-buffer popup))
          (kill-buffer agent)
          (kill-buffer opener))))))

(ert-deftest romacs-browser-desktop-zoom ()
  "Carry CEF's exact zoom level and apply it once, after a successful load."
  (romacs-browser-tests--with-stub
    (save-window-excursion
      (let* ((warm-restart-activate-functions nil)
             (url "https://example.org/zoom")
             (buffer (romacs-browser-make-buffer url))
             (call (symbol-function 'romacs-browser-call))
             requests record)
        (unwind-protect
            (cl-letf (((symbol-function 'romacs-browser-call)
                       (lambda (page method &optional params timeout)
                         (if (equal method "Romacs.page.zoom")
                             (progn (push params requests) '(:percent 110 :level 0.5))
                           (funcall call page method params timeout)))))
              (with-current-buffer buffer (romacs-browser-zoom-in))
              (setq record (romacs-browser-desktop-tests--record buffer))
              (should (equal (plist-get record :misc) (list :url url :zoom 0.5)))
              (kill-buffer buffer)
              (setq buffer (romacs-browser-desktop-tests--restore record))
              (switch-to-buffer buffer)
              (should-not (warm-restart--activate))
              (should (= (length requests) 1))
              (romacs-browser-wait-load romacs-browser-page 10)
              (romacs--browser-dispatch)
              (should (= romacs-browser--zoom-percent 110))
              (romacs-browser-reload)
              (romacs-browser-wait-load romacs-browser-page 10)
              (romacs--browser-dispatch)
              (should (equal requests '((:level 0.5) (:delta 0.5)))))
          (when (buffer-live-p buffer) (kill-buffer buffer)))))))

(defun romacs-browser-desktop-tests--reopen (early)
  "A fresh page after a crash no longer owns the previous zoom."
  (romacs-browser-tests--with-stub
    (save-window-excursion
      (let* ((url "https://example.org/reopen")
             (buffer (romacs-browser-make-buffer url)))
        (unwind-protect
            (progn
              (switch-to-buffer buffer)
              (romacs-browser-wait-load romacs-browser-page 10)
              (setq romacs-browser--zoom-percent 110 romacs-browser--zoom-level 0.5)
              (let ((romacs-browser-page-functions
                     (unless early romacs-browser-page-functions)))
                (ignore-errors (romacs-browser-call romacs-browser-page "Stub.crash" nil 30))
                (should (romacs-browser-tests--until
                         (lambda () (if early
                                        (plist-get (romacs-browser-page-state romacs-browser-page) :dead)
                                      (string-match-p "g opens it again" (buffer-string))))))
                (romacs-browser-reload))
              (romacs-browser-wait-load romacs-browser-page 10)
              (should (= romacs-browser--zoom-percent 100))
              (should (equal (plist-get (romacs-browser-desktop-tests--record buffer) :misc)
                             (list :url url))))
          (kill-buffer buffer))))))

(ert-deftest romacs-browser-desktop-reopened-zoom ()
  "Reopen before and after the page death event reaches Lisp."
  (romacs-browser-desktop-tests--reopen nil)
  (romacs-browser-desktop-tests--reopen t))

(ert-deftest romacs-browser-desktop-invalid-zoom ()
  "Discard malformed and out-of-range levels while keeping the saved URL."
  (let ((url "https://example.org/zoom"))
    (dolist (level '(-5.1 5.1 "1"))
      (let ((buffer (romacs-browser--desktop-restore nil "*web*" (list :url url :zoom level))))
        (unwind-protect
            (with-current-buffer buffer
              (should (equal (funcall desktop-save-buffer nil) (list :url url))))
          (kill-buffer buffer))))))

(defun romacs-browser-desktop-tests--retry-zoom (url level)
  "Retry the dead page at URL and require LEVEL on the first load only."
  (let ((dead romacs-browser-page)
        (buffer (current-buffer))
        (call (symbol-function 'romacs-browser-call))
        requests)
    (cl-letf (((symbol-function 'romacs-browser-call)
               (lambda (page method &optional params timeout)
                 (if (equal method "Romacs.page.zoom")
                     (progn (push (cons page params) requests) params)
                   (funcall call page method params timeout)))))
      (romacs-browser-reload)
      (should-not (eq dead romacs-browser-page))
      (should (eq (romacs-browser-page-buffer romacs-browser-page) buffer))
      (should-not requests)
      (should (equal (plist-get (romacs-browser-wait-load romacs-browser-page 10) :url) url))
      (romacs--browser-dispatch)
      (should (equal requests (list (list romacs-browser-page :level level))))
      (romacs-browser-reload)
      (romacs-browser-wait-load romacs-browser-page 10)
      (romacs--browser-dispatch)
      (should (= (length requests) 1)))))

(defun romacs-browser-desktop-tests--helper-failure (early)
  "A helper startup failure leaves the restored address retryable in place.
With EARLY, the start has failed before the page's buffer is set up."
  (romacs-browser-tests--with-stub
    (save-window-excursion
      (let* ((warm-restart-activate-functions nil)
             (url "http://[::1]:8000/retry")
             (level (if early -5 5))
             (record (plist-put (romacs-browser-desktop-tests--saved url)
                                :misc (list :url url :zoom level)))
             (buffer (romacs-browser-desktop-tests--restore record))
             failed)
        (unwind-protect
            (progn
              (romacs-browser-shutdown)
              (switch-to-buffer buffer)
              (let ((romacs-browser-cef-path (list (expand-file-name "missing" dir)))
                    (romacs-browser-opened-functions
                     (if early
                         (list (lambda (page) (setq failed (plist-get (romacs-browser-wait-load page 10) :dead))))
                       romacs-browser-opened-functions)))
                (should-not (warm-restart--activate))
                (should (eq failed early))
                (should (romacs-browser-tests--until
                         (lambda () (string-match-p "g opens it again" (buffer-string))))))
              (should (equal (plist-get (romacs-browser-desktop-tests--record buffer) :misc)
                             (plist-get record :misc)))
              (romacs-browser-desktop-tests--retry-zoom url level))
          (kill-buffer buffer))))))

(ert-deftest romacs-browser-desktop-helper-failure ()
  "The start fails after the page's buffer is set up, or before."
  (romacs-browser-desktop-tests--helper-failure nil)
  (romacs-browser-desktop-tests--helper-failure t))

(provide 'romacs-browser-desktop-tests)
;;; romacs-browser-desktop-tests.el ends here
