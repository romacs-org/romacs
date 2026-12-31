;;; romacs-browser-read.el --- A page read and driven as data  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; The agents' browser tools read and act in an isolated world, separate
;; from the page's scripts and the user's hints.  Its refs name elements
;; for one document.  A new document continues the page's numbering.
;; A redrawn link, or a button in a dialog or with context, keeps its ref
;; only for a unique match of role, name, link, context and dialog.
;;
;; Each visible control has a line with its ref, role, name and state.
;; Context distinguishes namesakes.  Passwords give only their length.
;; An open dialog comes first, then the main part of the page.
;; Text and outline share offsets, including Markdown heading marks and
;; expanded code views.  Find ranks passages and elements by words matched.
;;
;; A click reports loads, new pages and routes within the document.
;; Recheck focus just before sending input.  After typing, read the
;; field back in case the page moved focus between the check and input.
;; The document head reports changes and quiet time for the caller's wait.

;;; Code:

(require 'cl-lib)
(require 'romacs-browser)
(require 'romacs-browser-read-script)

(defvar romacs-browser--read-refs (make-hash-table)
  "Each page's next element ref: a new document's refs go on from its
last one's, so a ref names one element for the life of its page.")

(defun romacs-browser--read-call (page gesture timeout function &rest args)
  "Call the read world FUNCTION in PAGE with ARGS, JSON values, as the
user's own act when GESTURE, in TIMEOUT seconds at most (10 when nil),
and return its value (`romacs-browser-world-call').  Refs it gives go on
from PAGE's last (`romacs-browser--read-refs')."
  (let ((reply (romacs-browser-world-call page romacs-browser--read-world "call"
                                          (append (list (gethash page romacs-browser--read-refs 0) function) args)
                                          timeout gesture)))
    (puthash page (max (gethash page romacs-browser--read-refs 0) (plist-get reply :next)) romacs-browser--read-refs)
    (plist-get reply :value)))

(defun romacs-browser--read-forget (page type _plist)
  "Forget PAGE's refs once its event TYPE says it is closed."
  (when (eq type 'closed) (remhash page romacs-browser--read-refs)))

(add-hook 'romacs-browser-page-functions #'romacs-browser--read-forget)

(defun romacs-browser-read (page options &optional timeout)
  "PAGE's document as OPTIONS, a plist, ask, as a plist, in TIMEOUT
seconds at most (10 when nil): its :url, :title, :mutations and :quiet
\(`romacs-browser-read-head'), and as :include says, \"elements\",
\"text\", \"both\" or \"outline\":
- :elements, lines from the :from-th on while they take :budget bytes,
  :elementCount in all, :next_from the index of the rest or nil;
- :text, :textLimit characters from :offset, :textLength in all, :next
  the offset of the rest or nil;
- :outline, a line `INDEX @OFFSET # HEADING' a heading, while they take
  :budget bytes (0 for all), and :elementCount.
With :section, a heading's index or name, the text is that heading's
section, and :section its heading; else the stretch between two headings
where its words occur most, and :sectionBy \"words\"; else :error
`no-section', with :outline and :elementCount.  With :find, words (whole
words when :word), unless :include is \"elements\": :matches, a line
`@OFFSET [INDEX HEADING] TEXT' each of :matchLimit places from :offset
on where they all occur near each other (where none has them all,
those with the most of them, and :matchBy [MOST ALL]), :matchCount in
all, :next the offset of the rest or nil; unless :include is \"text\":
the :elements whose name has them all (with its context, when the name
has one of them), else the first :hrefLimit whose name and link have
them, paged as above."
  (romacs-browser--read-call page nil timeout "read" (romacs-browser--read-options options)))

(defun romacs-browser--read-options (options)
  "OPTIONS, a plist, as the JSON object `read' takes."
  (let ((object (make-hash-table :test #'equal)))
    (cl-loop for (key value) on options by #'cddr
             do (puthash (substring (symbol-name key) 1) (if (null value) :null value) object))
    object))

(defun romacs-browser-read-upload (page ref files)
  "Select FILES, a vector of local paths, in PAGE's file input REF."
  (let* ((id (romacs-browser-world-call page romacs-browser--read-world "upload"
                                        (list ref (length files)) nil nil t t))
         (object (list :objectId (or id (user-error "No file input at ref %s" ref)))))
    (unwind-protect
        (romacs-browser-call page "DOM.setFileInputFiles" (append object (list :files files)) 10)
      (ignore-errors (romacs-browser-call page "Runtime.releaseObject" object 1)))))

(defun romacs-browser-read-act (page ref action &optional value)
  "Do ACTION on PAGE's REF.  Click reports :loads, :opens, :routes and
:downloads.  Fill sets VALUE (:line) or asks the caller to type (:type).
Check `romacs-browser-read-ready' before typing or sending the first key.
Refusals give :error with :focus or :options, missing refs give :gone."
  (romacs-browser--read-call page (eq action 'click) nil "act" ref (symbol-name action) (or value :null)))

(defun romacs-browser-read-ready (page ref keys)
  "Check whether PAGE's REF can take text or, with KEYS, a key press.
Return :gone or :error on failure, or the field's :line before typing."
  (romacs-browser--read-call page nil nil "ready" ref (if keys t :false)))

(defun romacs-browser-read-state (page ref)
  "Return PAGE's REF as :line after typing, or :gone.
If REF lost focus and received no input since the last readiness check,
:left says where focus went."
  (romacs-browser--read-call page nil nil "state" ref))

(defun romacs-browser-read-head (page &optional timeout focus)
  "PAGE's :url and :title as its document says them, the document's
mutation count (:mutations), input and change event count (:inputs),
milliseconds since its last visible change (:quiet) and a :token per
document.  With FOCUS include the focused element's line as :focus
or nil.  TIMEOUT defaults to 10 seconds."
  (if focus
      (romacs-browser--read-call page nil timeout "head" t)
    (romacs-browser--read-call page nil timeout "head")))

(provide 'romacs-browser-read)
;;; romacs-browser-read.el ends here
