;;; terminal-image-history.el --- scaling probe  -*- lexical-binding: t -*-

;; One placement per scrollback row and a fixed strip in view. Only
;; projection of the last image preserves the spaces after "preview".
(scaling-probe terminal-image-history :gui t :work-only t :n 512 :k 8 :steps 12 :slope 20
  :setup (progn
           (require 'romacs-term)
           (setq romacs-keeper-enabled nil)
           (romacs-term "/bin/sh")
           (romacs--term-send
            romacs-term-session
            (format
             (concat "stty -echo; printf '\\033_Ga=t,f=32,s=1,v=1,i=1,q=2;AP8A/w==\\033\\\\'; "
                     "place() { printf '\\033_Ga=p,i=1,p=%%d,c=1,r=1,C=1,q=2;\\033\\\\' \"$1\"; }; "
                     "j=1; while [ $j -le %d ]; do place $j; echo; j=$((j+1)); done; "
                     "printf preview; for col in $(seq 8 39); do printf '\\033[%%dG' $col; "
                     "place $j; j=$((j+1)); done; printf '\\r'; cat\n")
             n))
           (current-buffer))
  :setup-ready (with-current-buffer "*romacs-term*"
                 (save-excursion
                   (goto-char (point-max))
                   (re-search-backward "^preview \\{32\\}$" (max (point-min) (- (point) 256)) t)))
  :body (with-current-buffer it
          (set-face-attribute 'default nil :foreground (if (zerop (% i 2)) "#fcfcfc" "#ededed"))))
