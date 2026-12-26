;;; page-replace.el --- scaling probe  -*- lexical-binding: t -*-

;; A page (romacs-page.el) of N tags, from amidst which point moves on by a
;; row, in which the count of a row above them all changes, and work under them
;; is heard of, as in Mail's home: each step writes one item and a mark, and is
;; laid out where the window is, however many tags there are.  A redisplay reads
;; as many lines of the buffer as the window has rows, of 64 chips each: more
;; than those follow the middle at both sizes, which is as far into its line,
;; and the names are as long.  What a step still grows by, 220 to 300
;; instructions a tag as measured, is the display's reading of the properties
;; of a long text: Lisp here has no part in it.  To walk the tags once costs
;; thousands.

(defun scaling--page-count (i)
  "The section `counts' as step I has it."
  (romacs-page-section 'counts "Counts" 'rows (list (romacs-page-item 'all "All" :note (number-to-string (+ 100 i))))))

(scaling-probe page-replace :gui t :n 5120 :k 5 :steps 20 :work-only t :slope 500
  :setup (let ((buffer (switch-to-buffer (get-buffer-create "scaling-page"))))
           (require 'romacs-page)
           (special-mode)
           (romacs-page-mode)
           (romacs-page-show
            (list (scaling--page-count 0)
                  (romacs-page-section 'tags "Tags" 'chips
                                       (cl-loop for i below n collect (romacs-page-item i (format "tag-%05d" i) :note "7")))
                  (romacs-page-section 'work "Work" 'rows (list (romacs-page-item 'sync "Sync" :state 'running :note "syncing")))))
           (romacs-page-goto 'tags (/ n 2))
           (recenter)
           buffer)
  :body (with-current-buffer it
          (romacs-page-down 1)
          (romacs-page-replace (scaling--page-count (1+ i)))
          (romacs-page-heard 'work 'sync)))
