;;; romacs-mail-search-handover-tests.el --- Search ownership across replies -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Drive the field and the real daemon.  Hold successful replies at the
;; request boundary so delivery order does not depend on scheduler timing.

;;; Code:

(require 'ert)
(require 'cl-lib)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-mail-field-test-support))

(defun romacs-mail-handover--with-db (run)
  "Close this connection's index after RUN, even if a list kept it offline."
  (let ((conn romacs-mail--conn) (db (romacs-mail-index-db)))
    (unwind-protect (funcall run)
      (setf (romacs-mail--conn-db conn) nil)
      (sqlite-close db))))

(defun romacs-mail-handover--index (count run)
  "Index COUNT threads in a private daemon and call RUN."
  (romacs-mail-test-buffers--excursion
    (let* ((prog (romacs-mail-e2e--program))
           (dir (romacs-test-socket-directory "handover-"))
           (process-environment (copy-sequence process-environment))
           (romacs-mail-root (expand-file-name "mail" dir))
           (romacs-mail-program prog)
           (romacs-mail-accounts '(("Work" :address "me@example.org" :maildir "Work")))
           (romacs-mail--conn nil) (romacs-mail--was-connected nil) (romacs-mail--replaced nil)
           (romacs-mail--reconnect-timer nil) (romacs-mail--reconnect-delay 0.25)
           (romacs-mail--autostart-timer nil) (romacs-mail-autostart nil)
           (romacs-mail-status-functions nil) (romacs-mail-reconnect-functions nil)
           (romacs-mail-changed-functions nil) (romacs-mail-tags-functions nil)
           (romacs-mail--tag-counts nil) (romacs-mail--folders nil) (romacs-mail--tags-asked 0)
           (romacs-mail--tags-read 0) (romacs-mail--tags-old 0)
           daemon)
      (unwind-protect
          ;; SMELL(test-stub): Never start a detached daemon outside the fixture.
          (cl-letf (((symbol-function 'romacs-mail--spawn-daemon) #'ignore)
                    ((symbol-function 'romacs-layer-notify) #'ignore))
            (dolist (key '("XDG_RUNTIME_DIR" "XDG_DATA_HOME" "XDG_STATE_HOME"))
              (let ((path (expand-file-name key dir)))
                (make-directory path)
                (setenv key path)))
            (dolist (mail (romacs-mail-search-field-tests--mails count))
              (apply #'romacs-mail-e2e--message romacs-mail-root mail))
            (setq daemon (make-process :name "mail-handover" :command (list prog "serve")
                                       :connection-type 'pipe :noquery t :buffer nil))
            (should (romacs-mail-e2e--wait (lambda () (file-exists-p (romacs-mail-socket-path)))))
            (romacs-mail-e2e--indexed count)
            (romacs-mail-handover--with-db run))
        ;; A reconnect may have opened a second index while other views live.
        (when-let* ((db (and romacs-mail--conn (romacs-mail--conn-db romacs-mail--conn))))
          (setf (romacs-mail--conn-db romacs-mail--conn) nil)
          (sqlite-close db))
        (romacs-mail-disconnect)
        (when (and daemon (process-live-p daemon)) (delete-process daemon))
        (delete-directory dir t)))))

(defmacro romacs-mail-handover--with (count &rest body)
  "Run BODY in a unique list of COUNT indexed threads."
  (declare (indent 1) (debug t))
  `(romacs-mail-handover--index
    ,count
    (lambda ()
      (let ((romacs-mail-find-live-delay 0) (romacs-mail-query-history nil)
            (romacs-mail-search-field-tests--wrong nil) (romacs-mail-search-typing--left nil)
            (enable-recursive-minibuffers t))
        (save-window-excursion
          (let ((destination (generate-new-buffer "*handover*"))
                (completions--background-update-timer nil))
            (unwind-protect
                (progn
                  (switch-to-buffer destination)
                  (romacs-mail-search--open "*" (buffer-name))
                  (should (romacs-mail-e2e--wait #'romacs-mail-search-field-tests--settled-p))
                  ,@body)
              (romacs-mail-search-typing--end-left)
              (when (buffer-live-p destination) (kill-buffer destination))
              (when completions--background-update-timer
                (cancel-timer completions--background-update-timer)))))))))

(ert-deftest romacs-mail-handover-refuses-a-session-in-use ()
  (romacs-mail-test-buffers--should-refuse (lambda (body) (romacs-mail-handover--with 1 (funcall body)))))

(defun romacs-mail-handover--type (keys capture)
  "Type KEYS with an idle interval between keys, calling CAPTURE at F6."
  (cl-letf (((symbol-function 'sit-for) #'always))
    (romacs-mail-search-field-tests--type keys capture)))

(defun romacs-mail-handover--hold (send params callback save)
  "SEND a search with PARAMS and SAVE delivery to CALLBACK for later."
  (funcall send "search" params
           (lambda (result err)
             (funcall save (lambda () (should-not err) (funcall callback result err))))))

(defun romacs-mail-handover--complete (count)
  "Check the complete result of COUNT threads, including the last row."
  (should (romacs-list-rows-grow))
  (should (romacs-mail-search-field-tests--settled-p))
  (should-not (romacs-mail-search-state-partial romacs-mail-search--state))
  (should romacs-mail-search--seen)
  (should (equal (romacs-mail-search--all) (cons "lamps" romacs-mail-search--seen)))
  (let ((rows (romacs-list-shown-rows)))
    (should (length= rows count))
    (should (string-prefix-p "Lamps " (plist-get (aref (plist-get (nth (1- count) rows) :cells) 6) :subject)))))

(defun romacs-mail-handover--promote (count)
  "Take a settled preview of COUNT matches into an existing list."
  (let ((list (current-buffer)) (send (symbol-function 'romacs-mail-request))
        donor slot requests deliver)
    (cl-letf (((symbol-function 'romacs-mail-request)
               (lambda (method params &optional callback admit)
                 (if (and donor (equal method "search"))
                     (progn (push params requests)
                            (romacs-mail-handover--hold send params callback (lambda (fn) (setq deliver fn))))
                   (funcall send method params callback admit)))))
      (romacs-mail-handover--type
       "/ lamps <f5> <f6> RET"
       (lambda ()
         (setq donor (window-buffer (minibuffer-selected-window))
               slot (buffer-local-value 'romacs-mail-search--slot donor))
         (should slot)))
      (should (eq list (window-buffer)))
      (should-not (buffer-live-p donor))
      (should (eq slot romacs-mail-search--slot))
      (should (equal "lamps" (romacs-mail-search--query)))
      (should (equal "lamps" (romacs-mail-search--filter)))
      (if (= count 200) (should-not requests)
        (should (length= requests 1))
        (should (equal (gethash "query" (car requests)) "lamps"))
        (should (eql (gethash "replace" (car requests)) (cdr slot)))
        (should-not (gethash "limit" (car requests)))
        (should (romacs-mail-search-state-partial romacs-mail-search--state))
        (should-not romacs-mail-search--seen)
        (should-error (romacs-mail-search--all) :type 'user-error)
        (goto-char (romacs-list-rows--from))
        (forward-line 2)
        (let ((id (plist-get (romacs-list-row) :id)))
          (should (romacs-mail-e2e--wait (lambda () deliver)))
          (funcall deliver)
          (should (eql id (plist-get (romacs-list-row) :id))))
        (should (length= requests 1)))
      (romacs-mail-handover--complete count))))

(ert-deftest romacs-mail-handover-201-needs-whole-search ()
  (romacs-mail-handover--with 224 (romacs-mail-handover--promote 201)))

(ert-deftest romacs-mail-handover-200-already-whole ()
  (romacs-mail-handover--with 223 (romacs-mail-handover--promote 200)))

(ert-deftest romacs-mail-handover-direct-rows-survive-disconnect ()
  (romacs-mail-handover--with 4
    (let (donor)
      (romacs-mail-handover--type
       "/ tag:inbox <f5> <f6> RET"
       (lambda ()
         (setq donor (window-buffer (minibuffer-selected-window)))
         (should-not (buffer-local-value 'romacs-mail-search--slot donor))
         (romacs-mail-disconnect)))
      (should-not (buffer-live-p donor))
      (should-not romacs-mail--conn)
      (should (equal "tag:inbox" (romacs-mail-search--filter)))
      (should (romacs-list-rows-grow))
      (should (length= (romacs-list-shown-rows) 4)))))

(ert-deftest romacs-mail-handover-interrupted-transfer-can-refresh ()
  (romacs-mail-handover--with 4
    (let ((list (current-buffer)) donor)
      (with-temp-buffer
        (setq donor (current-buffer))
        (romacs-mail-search--open "lamps" (buffer-name))
        (should (romacs-mail-e2e--wait #'romacs-mail-search-field-tests--settled-p))
        (with-current-buffer list
          ;; SMELL(test-stub): Quit precisely after slot transfer, before drawing.
          (cl-letf (((symbol-function 'romacs-mail-search--show-source)
                     (lambda (&rest _) (signal 'quit nil))))
            (should (eq 'stopped
                        (condition-case nil (romacs-mail-search--take-typed donor "lamps" nil)
                          (quit 'stopped)))))))
      (should-not (buffer-live-p donor))
      (should-not (romacs-mail-search-state-asked romacs-mail-search--state))
      (should-error (romacs-mail-search--all) :type 'user-error)
      (romacs-mail-search-refresh)
      (should (romacs-mail-e2e--wait #'romacs-mail-search-field-tests--settled-p))
      (romacs-mail-handover--complete 3))))

(defun romacs-mail-handover--changed (params)
  "Deliver PARAMS to the current list alone."
  (let ((list (current-buffer)))
    (cl-letf (((symbol-function 'buffer-list) (lambda (&rest _) (list list))))
      (romacs-mail-search--on-changed params))))

(ert-deftest romacs-mail-handover-late-hit-after-change ()
  (romacs-mail-handover--with 3
    (let* ((id (plist-get (car (romacs-list-shown-rows)) :id))
           (row (vector (vector id)))
           (hits romacs-mail-search--hits)
           (reply (romacs-agent-rpc-object "hits" (vector (romacs-agent-rpc-object "thread" id))))
           callbacks)
      (cl-letf (((symbol-function 'romacs-mail-request)
                 (lambda (method _params &optional callback _admit)
                   (when (equal method "hits") (push callback callbacks)))))
        (romacs-mail-search--want-hits (current-buffer) "*" hits row)
        (romacs-mail-handover--changed (romacs-agent-rpc-object "threads" (vector id)))
        (romacs-mail-search--want-hits (current-buffer) "*" hits row)
        (should (length= callbacks 2))
        (funcall (cadr callbacks) reply nil)
        (should (consp (gethash id hits)))
        (funcall (car callbacks) reply nil)
        (should (hash-table-p (gethash id hits)))))))

(defun romacs-mail-handover--replay (list)
  "Run the reconnect hook for LIST alone."
  (cl-letf (((symbol-function 'buffer-list) (lambda (&rest _) (list list))))
    (romacs-mail-search--on-reconnect)))

(ert-deftest romacs-mail-handover-queued-refresh-runs-once ()
  (romacs-mail-handover--with 4
    (let ((list (current-buffer)) (send (symbol-function 'romacs-mail-request)) calls)
      (romacs-mail-disconnect)
      (setq romacs-mail--was-connected t)
      (let ((romacs-mail-reconnect-functions (list (lambda () (romacs-mail-handover--replay list)))))
        (cl-letf (((symbol-function 'romacs-mail-request)
                   (lambda (method params &optional callback admit)
                     (when (equal method "search") (push (romacs-mail-connected-p) calls))
                     (funcall send method params callback admit))))
          (romacs-mail-search-refresh)
          (should (romacs-mail-e2e--wait #'romacs-mail-search-field-tests--settled-p))
          (should (equal calls '(nil))))))))

(ert-deftest romacs-mail-handover-coalesces-changes-during-refresh ()
  (romacs-mail-handover--with 4
    (let ((send (symbol-function 'romacs-mail-request)) requests)
      (cl-letf (((symbol-function 'romacs-mail-request)
                 (lambda (method params &optional callback admit)
                   (when (equal method "search") (push params requests))
                   (funcall send method params callback admit))))
        (romacs-mail-search-refresh)
        (dotimes (_ 3) (romacs-mail-handover--changed nil))
        (should (length= requests 1))
        (should (romacs-mail-e2e--wait #'romacs-mail-search-field-tests--settled-p))
        (should (length= requests 2))))))

(defun romacs-mail-handover--disconnect (unexpected)
  "End the connection with a stale refresh pending, UNEXPECTED for a peer drop."
  (let* ((list (current-buffer)) (send (symbol-function 'romacs-mail-request))
         (romacs-mail-reconnect-functions (list (lambda () (romacs-mail-handover--replay list))))
         calls spawned)
    ;; Leave the request pending in the real connection until teardown.
    (cl-letf (((symbol-function 'romacs-agent-rpc-send) #'ignore))
      (romacs-mail-search-refresh))
    (romacs-mail-handover--changed nil)
    (should (romacs-mail-view-asked-p "search"))
    (cl-letf (((symbol-function 'romacs-mail-request)
               (lambda (method params &optional callback admit)
                 (when (equal method "search") (push (romacs-mail-connected-p) calls))
                 (funcall send method params callback admit)))
              ;; SMELL(test-stub): Detect any attempt to spawn during teardown.
              ((symbol-function 'romacs-mail--spawn-daemon) (lambda () (setq spawned t))))
      (if unexpected (romacs-mail--drop romacs-mail--conn) (romacs-mail-disconnect))
      (should-not calls)
      (should-not spawned)
      (should-not romacs-mail--conn)
      (should-not (romacs-mail-view-asked-p "search"))
      (should (romacs-mail-search-state-stale romacs-mail-search--state))
      (if (not unexpected) (should-not romacs-mail--reconnect-timer)
        (should romacs-mail--reconnect-timer)
        (should (romacs-mail-e2e--wait #'romacs-mail-search-field-tests--settled-p))
        (should (length= calls 1))
        (should (car calls))
        (should (length= (romacs-list-shown-rows) 4))))))

(ert-deftest romacs-mail-handover-explicit-disconnect-stays-offline ()
  (romacs-mail-handover--with 4 (romacs-mail-handover--disconnect nil)))

(ert-deftest romacs-mail-handover-peer-drop-replays-only-when-ready ()
  (romacs-mail-handover--with 4 (romacs-mail-handover--disconnect t)))

(defun romacs-mail-handover--occupy (number)
  "Fill slots through NUMBER on the new daemon with a different result."
  (let (slot)
    (while (or (null slot) (< slot number))
      (let (answer)
        (romacs-mail-request "search" (romacs-agent-rpc-object "query" "boats")
                             (lambda (result err) (setq answer (or result err))))
        (should (romacs-mail-e2e--wait (lambda () answer)))
        (should (eql 1 (gethash "total" answer)))
        (setq slot (gethash "search" answer))
        (should (integerp slot))))
    (should (eql slot number))))

(ert-deftest romacs-mail-handover-disconnected-preview-needs-fresh-search ()
  (romacs-mail-handover--with 4
    (let ((send (symbol-function 'romacs-mail-request)) old donor queued)
      (cl-letf (((symbol-function 'romacs-mail-request)
                 (lambda (method params &optional callback admit)
                   (if (and old (equal method "search"))
                       (progn (push (list method params callback) queued) nil)
                     (funcall send method params callback admit)))))
        (romacs-mail-handover--type
         "/ lamps <f5> <f6> RET"
         (lambda ()
           (setq donor (window-buffer (minibuffer-selected-window))
                 old (buffer-local-value 'romacs-mail-search--slot donor))
           (should old)
           (romacs-mail-disconnect))))
      (should-not (buffer-live-p donor))
      (should (length= queued 1))
      (let ((params (cadar queued)))
        (should (equal "lamps" (gethash "query" params)))
        (should-not (gethash "replace" params))
        (should-not (gethash "limit" params)))
      (should-error (romacs-mail-search--all) :type 'user-error)
      (romacs-mail-handover--index
       5 (lambda ()
           (romacs-mail-handover--occupy (cdr old))
           (apply #'romacs-mail-request (car queued))
           (should (romacs-mail-e2e--wait #'romacs-mail-search-field-tests--settled-p))
           (should (eq (car romacs-mail-search--slot) romacs-mail--conn))
           (should-not (eql (cdr old) (romacs-mail-search-slot-number)))
           (romacs-mail-handover--complete 4))))))

(ert-deftest romacs-mail-handover-repeated-filter-needs-readable-rows ()
  (romacs-mail-handover--with 4
    (romacs-mail-search-filter "lamps")
    (should (romacs-mail-e2e--wait #'romacs-mail-search-field-tests--settled-p))
    (should romacs-mail-search--slot)
    (romacs-mail-disconnect)
    (romacs-mail-search-filter "lamps")
    (should (romacs-mail-view-asked-p "search"))
    (should (romacs-mail-e2e--wait #'romacs-mail-search-field-tests--settled-p))
    (should (eq (car romacs-mail-search--slot) romacs-mail--conn))
    (romacs-mail-handover--complete 3)))

(defun romacs-mail-handover--delay (query)
  "Ask for QUERY and return (SLOT . DELIVER) after the daemon answers."
  (let ((send (symbol-function 'romacs-mail-request)) reply)
    (cl-letf (((symbol-function 'romacs-mail-request)
               (lambda (method params &optional callback admit)
                 (if (equal method "search")
                     (funcall send method params
                              (lambda (result err)
                                (setq reply (cons (and result (gethash "search" result))
                                                  (lambda () (funcall callback result err))))))
                   (funcall send method params callback admit)))))
      (romacs-mail-search--run query query t)
      (should (romacs-mail-e2e--wait (lambda () reply)))
      (should (integerp (car reply)))
      reply)))

(defmacro romacs-mail-handover--releases (numbers &rest body)
  "Record slot NUMBERS released during BODY, still sending each request."
  (declare (indent 1) (debug (symbolp body)))
  `(let ((,numbers nil) (request (symbol-function 'romacs-mail-request)))
     (cl-letf (((symbol-function 'romacs-mail-request)
                (lambda (method params &optional callback admit)
                  (when (equal method "release") (push (gethash "search" params) ,numbers))
                  (funcall request method params callback admit))))
       ,@body)))

(ert-deftest romacs-mail-handover-late-donor-keeps-transferred-slot ()
  (romacs-mail-handover--with 100
    (let (donor old slot)
      (romacs-mail-handover--type
       "/ lamps <f5> <f6> RET"
       (lambda ()
         (setq donor (window-buffer (minibuffer-selected-window)))
         (with-current-buffer donor
           (setq slot romacs-mail-search--slot
                 old (romacs-mail-handover--delay "boats"))
           (should (eql (car old) (cdr slot)))
           (romacs-mail-search--run "lamps" "lamps" t)
           (should (romacs-mail-e2e--wait #'romacs-mail-search-field-tests--settled-p)))))
      (should-not (buffer-live-p donor))
      (should (equal slot romacs-mail-search--slot))
      (romacs-mail-handover--releases released
        (funcall (cdr old))
        (should-not released))
      (should (< (length (romacs-list-shown-rows)) 90))
      (romacs-mail-handover--complete 90))))

(ert-deftest romacs-mail-handover-killed-list-releases-replaced-slot-once ()
  (romacs-mail-handover--with 4
    (romacs-mail-search-filter "lamps")
    (should (romacs-mail-e2e--wait #'romacs-mail-search-field-tests--settled-p))
    (let ((old (romacs-mail-handover--delay "boats")))
      (should (eql (car old) (romacs-mail-search-slot-number)))
      (romacs-mail-handover--releases released
        (kill-buffer (current-buffer))
        (should (equal released (list (car old))))
        (funcall (cdr old))
        (should (equal released (list (car old))))))))

(ert-deftest romacs-mail-handover-mode-change-releases-new-orphan ()
  (romacs-mail-handover--with 4
    (should-not romacs-mail-search--slot)
    (let ((old (romacs-mail-handover--delay "lamps")))
      (romacs-mail-handover--releases released
        (fundamental-mode)
        (should-not released)
        (funcall (cdr old))
        (should (equal released (list (car old))))))))

(provide 'romacs-mail-search-handover-tests)
;;; romacs-mail-search-handover-tests.el ends here
