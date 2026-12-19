;;; romacs-media-client.el --- One media helper per buffer  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; One supervised child owns playback.  Only commands and status cross
;; this connection.  The display reads pictures on its own stream.

;;; Code:

(require 'romacs-service)

(defcustom romacs-media-program nil
  "Absolute path to the romacs-media helper, or nil for automatic discovery."
  :type '(choice (const :tag "Automatic" nil) file)
  :group 'romacs-service)

(cl-defstruct (romacs-media-client (:conc-name romacs-media-client--))
  "A buffer and its current playback resources and callbacks."
  buffer name stream surface ended on-error playlist)

(defvar-local romacs-media-client--current nil)

(defun romacs-media-client--program ()
  (or romacs-media-program
      (and invocation-directory (expand-file-name "romacs-media" invocation-directory))))

(defun romacs-media-client--dispatch (client function &rest args)
  (let ((buffer (romacs-media-client--buffer client)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (when (eq client romacs-media-client--current)
          (apply function args))))))

(defun romacs-media-client-close ()
  "Stop this buffer's helper and release its stream and surface."
  (when-let* ((client romacs-media-client--current)
              (name (romacs-media-client--name client)))
    (setq romacs-media-client--current nil)
    (remove-hook 'kill-buffer-hook #'romacs-media-client-close t)
    (remove-hook 'change-major-mode-hook #'romacs-media-client-close t)
    (when-let* ((ended (romacs-media-client--ended client)))
      (remove-hook 'romacs-surface-stream-ended-functions ended))
    (when-let* ((stream (romacs-media-client--stream client)))
      (ignore-errors (romacs-surface-detach-stream stream)))
    (when-let* ((surface (romacs-media-client--surface client)))
      (romacs-surface-destroy surface))
    (when-let* ((service (romacs-service-get name))
                (socket (romacs-service-socket-path service)))
      (romacs-service-close service t)
      (romacs-service-unregister name)
      (dolist (path (list socket (concat socket ".frames")))
        (ignore-errors (delete-file path))))))

(defun romacs-media-client--fail (client message)
  (romacs-media-client--dispatch
   client (lambda ()
            (romacs-media-client-close)
            (funcall (romacs-media-client--on-error client) message))))

(defun romacs-media-client-command (&rest strings)
  "Send STRINGS as a single mpv command with separate arguments."
  (romacs-media-client--command strings nil))

(defun romacs-media-client--command (strings success)
  (let ((client romacs-media-client--current))
    (unless client (user-error "No active media player"))
    (romacs-service-request
     (romacs-media-client--name client) "command"
     (romacs-service-object "args" (vconcat strings))
     (if success (lambda (_result) (romacs-media-client--dispatch client success)) #'ignore)
     (lambda (err)
       (let ((reason (if (hash-table-p err) (gethash "message" err "Media command failed")
                       (plist-get err :message))))
         (if (equal (car strings) "loadfile")
             (romacs-media-client--fail client reason)
           (romacs-media-client--dispatch client #'message "Media control failed: %s" reason)))))))

(defun romacs-media-client--status (params)
  (cl-loop for key in '(time duration volume speed pause index width height audio subtitle)
           for val = (gethash (symbol-name key) params :null)
           unless (eq val :null) collect (cons key (unless (eq val :false) val))))

(defun romacs-media-client--event (client on-status method params)
  (pcase method
    ("status" (romacs-media-client--dispatch client on-status (romacs-media-client--status params)))
    ("track-error"
     (let ((reason (gethash "message" params "Playback failed")))
       (if (romacs-media-client--playlist client)
           (progn
             (romacs-media-client--dispatch client on-status (list (cons 'track-error reason)))
             (romacs-media-client--dispatch client #'message "Skipping unplayable media: %s" reason))
         (romacs-media-client--fail client reason))))
    ("error" (romacs-media-client--fail client (gethash "message" params "Playback failed")))))

(defun romacs-media-client--load (source)
  "Queue SOURCE in order with at most one outstanding load request."
  (if (not (vectorp source))
      (romacs-media-client-command "loadfile" source)
    (cl-labels ((load-track (index)
                  (romacs-media-client--command
                   (if (zerop index) (list "loadfile" (aref source index))
                     (list "loadfile" (aref source index) "append"))
                   (when (< (1+ index) (length source))
                     (lambda () (load-track (1+ index)))))))
      (load-track 0))))

(defun romacs-media-client--start (client service source on-ready)
  (condition-case err
      (let* ((path (concat (romacs-service-socket-path service) ".frames"))
             (stream (romacs-surface-connect-stream path))
             (ended (lambda (id reason)
                      (when (eql id stream)
                        (romacs-media-client--fail client (format "Media stream ended (%s)" reason))))))
        (setf (romacs-media-client--stream client) stream
              (romacs-media-client--ended client) ended)
        (add-hook 'romacs-surface-stream-ended-functions ended)
        (let ((surface (or (romacs-surface-bind stream 1) (error "Playback needs a display"))))
          (setf (romacs-media-client--surface client) surface)
          (romacs-media-client--load source)
          (romacs-media-client--dispatch client on-ready surface)))
    (error (romacs-media-client--fail client (error-message-string err)))))

(defun romacs-media-client--register (client source on-ready on-status)
  (romacs-service-register
   (romacs-media-client--name client)
   :description "Media player" :program "romacs-media"
   :program-option #'romacs-media-client--program
   :install-hint "Install romacs-media and libmpv or set romacs-media-program"
   :supervise 'child :reconnect nil
   :on-state
   (lambda (service _old phase)
     (pcase phase
       ('ready (romacs-media-client--dispatch client #'romacs-media-client--start
                                              client service source on-ready))
       ('failed (romacs-media-client--fail
                 client (plist-get (plist-get (romacs-service-status service) :last-error) :message)))
       ('stopped (romacs-media-client--fail client "Media service stopped"))))
   :on-event (lambda (_service method params)
               (romacs-media-client--event client on-status method params))))

(defun romacs-media-client-open (source on-ready on-status on-error)
  "Play SOURCE in this buffer, replacing any previous player.
SOURCE may also be a nonempty vector of local media files.
Call ON-READY with a surface id, ON-STATUS with a symbol-keyed alist
and ON-ERROR with an error string, all in this buffer."
  (romacs-media-client-close)
  (let* ((name (make-symbol (format "media-%d-%x" (emacs-pid) (random most-positive-fixnum))))
         (client (make-romacs-media-client :buffer (current-buffer) :name name :on-error on-error
                                            :playlist (and (vectorp source) (> (length source) 1)))))
    (setq romacs-media-client--current client)
    (add-hook 'kill-buffer-hook #'romacs-media-client-close nil t)
    (add-hook 'change-major-mode-hook #'romacs-media-client-close nil t)
    (condition-case err
        (romacs-service-connect (romacs-media-client--register client source on-ready on-status))
      (error (romacs-media-client--fail client (error-message-string err))))))

(provide 'romacs-media-client)
;;; romacs-media-client.el ends here
