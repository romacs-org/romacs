;;; sqlite-sets.el --- scaling probe  -*- lexical-binding: t -*-

;; N result sets of one database, all kept.  The VM lists each sqlite
;; object weakly, to close it at the session's end (sqlite.rs `Open'), and
;; looks for dead ones only when the list has doubled: each set costs the
;; same however many are held.
(defvar scaling--sqlite-sets nil "The sets the `sqlite-sets' probe keeps.")
(scaling-probe sqlite-sets :n 4000
  :setup (progn (setq scaling--sqlite-sets nil) (sqlite-open))
  :body (dotimes (_ n)
          (push (sqlite-select it "select 1" nil 'set) scaling--sqlite-sets))
  :cleanup (progn (mapc #'sqlite-finalize scaling--sqlite-sets)
                  (setq scaling--sqlite-sets nil)
                  (sqlite-close it)))
