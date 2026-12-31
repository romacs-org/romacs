;;; romacs-agent-browser-open-tests.el --- Pages as they open: events and their text -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'cl-lib)
(require 'romacs-agent-browser)
(require 'romacs-agent-browser-tests)
(require 'romacs-browser-read)

(defvar romacs-browser-adblock-lists)
(defvar romacs-browser-adblock--sent)
(defvar romacs-browser-popup-claim-functions)
(defvar romacs-browser-popup-close-action)
(defvar romacs-browser-dialogs-claim-functions)

(ert-deftest romacs-agent-browser-open-hears-load-during-show ()
  (let ((romacs-agent-browser--watches nil)
        (romacs-agent-browser--opened (make-hash-table))
        (romacs-agent-browser--owners (make-hash-table))
        (romacs-browser-page-functions nil)
        (romacs-browser-popup-claim-functions nil)
        (romacs-browser-dialogs-claim-functions nil)
        (romacs-agent-browser--timer nil)
        buffer)
    (cl-letf (((symbol-function 'romacs-browser-open-page) (lambda (_ b) (setq buffer b) 42))
              ((symbol-function 'romacs-browser-close-page) #'ignore)
              ((symbol-function 'romacs-agent-browser--show)
               (lambda (page) (run-hook-with-args 'romacs-browser-page-functions page 'load-finished nil)))
              ((symbol-function 'romacs-browser-load-ended) #'always)
              ((symbol-function 'romacs-agent-browser--settled) (lambda (_ verdict _) (list verdict))))
      (unwind-protect
          (progn
            (should (eq (romacs-agent-browser--open (romacs-mcp--object "url" "https://example.invalid/" "show" t))
                        'done))
            (should-not romacs-agent-browser--watches))
        (when (timerp romacs-agent-browser--timer) (cancel-timer romacs-agent-browser--timer))
        (when (buffer-live-p buffer) (kill-buffer buffer))))))

(ert-deftest romacs-agent-browser-shown-popup-closes-itself-on-cef ()
  "Showing a hidden login popup preserves its close action and the user's window."
  (romacs-agent-browser-tests--on-cef '(("one.html" . "<title>Opener</title>"))
    (save-window-excursion
      (delete-other-windows)
      (let* ((original (selected-window))
             (buffer (window-buffer original))
             (opener (gethash "page" (romacs-agent-browser-tests--call
                                      #'romacs-agent-browser--open "url" (funcall url "one.html")))))
        (dolist (romacs-browser-popup-close-action '(kill bury keep))
          (romacs-agent-browser-tests--value opener "window.login = open('about:blank', '_blank', 'width=400'), 1")
          (let* ((page (romacs-agent-browser-tests--until
                        (lambda () (car (remq opener (romacs-browser-pages))))))
                 (popup (car (gethash page romacs-agent-browser--opened))))
            (should (buffer-live-p popup))
            (should-not (get-buffer-window popup))
            (unwind-protect
                (progn
                  (romacs-agent-browser-tests--call #'romacs-agent-browser--show-tool "page" page)
                  (should (get-buffer-window popup))
                  (romacs-agent-browser-tests--value page "onmessage = () => window.close(), 1")
                  (romacs-agent-browser-tests--value opener "login.postMessage('done', '*')")
                  (should (romacs-agent-browser-tests--until (lambda () (not (romacs-browser-page-buffer page)))))
                  (should (eq (selected-window) original))
                  (should (eq (window-buffer original) buffer))
                  (if (eq romacs-browser-popup-close-action 'keep)
                      (should (get-buffer-window popup))
                    (should (equal (window-list) (list original))))
                  (should (eq (buffer-live-p popup) (not (eq romacs-browser-popup-close-action 'kill)))))
              (when (buffer-live-p popup) (kill-buffer popup)))))))))

(defconst romacs-agent-browser-open-tests--cut-emoji
  '(("cut.html" . "<meta charset=utf-8><p></p>
<script>document.querySelector('p').textContent = 'cut 😀'.slice(0, -1)</script>")))

(ert-deftest romacs-agent-browser-snapshot-cut-emoji-on-cef ()
  (romacs-agent-browser-tests--on-cef romacs-agent-browser-open-tests--cut-emoji
    (let* ((open (romacs-agent-browser-tests--call #'romacs-agent-browser--open
                                                  "url" (funcall url "cut.html") "include" "none"))
           (read (romacs-agent-browser-tests--call #'romacs-agent-browser--snapshot
                                                  "page" (gethash "page" open) "include" "text")))
      (should (equal (gethash "text" read) "cut �")))))

(provide 'romacs-agent-browser-open-tests)
;;; romacs-agent-browser-open-tests.el ends here
