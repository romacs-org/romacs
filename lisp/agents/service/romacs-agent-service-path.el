;;; romacs-agent-service-path.el --- Private directories for agent transports  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Without XDG_RUNTIME_DIR, agent sockets live below a shared temporary
;; directory.  Resolve only its own alias so the checks reject symlinks
;; below it while socket names keep the short /tmp prefix on macOS.

;;; Code:

(require 'romacs-agent-core)
(require 'romacs-service-socket)
(require 'xdg)

(defun romacs-agent-service-directory (name)
  "Return the socket directory for transport NAME.
Without XDG_RUNTIME_DIR, ensure each fallback directory is private."
  (let ((root (romacs-agent--runtime-root)))
    (unless (xdg-runtime-dir)
      (let ((dir (file-truename (expand-file-name "../../.." root))))
        (dolist (part (list (format "romacs%d" (user-uid)) "romacs" "agents" name))
          (setq dir (romacs-service-ensure-private-dir (expand-file-name part dir))))))
    (expand-file-name name root)))

(provide 'romacs-agent-service-path)
;;; romacs-agent-service-path.el ends here
