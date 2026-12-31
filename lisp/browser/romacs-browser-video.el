;;; romacs-browser-video.el --- Video download commands for browser buffers  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Commands and opt-in playback detection for downloading ordinary
;; HTTP(S) video sources in browser buffers: `C-c C-v d'
;; (`romacs-browser-video-download'), `C-c C-v l'
;; (`romacs-browser-video-choose'), `C-c C-v n'
;; (`romacs-browser-video-toggle-notify'), and `C-c C-v a'
;; (`romacs-browser-video-toggle-auto').

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'url-parse)
(require 'romacs-menu-registry)
(require 'romacs-browser)
(require 'romacs-browser-downloads)

(declare-function romacs-browser-page-state "prims/browser.rs" (id))
(autoload 'romacs-browser-video-start "romacs-browser-video-jobs")
(autoload 'romacs-browser-video-formats "romacs-browser-video-jobs")
(declare-function romacs-browser-video-start "romacs-browser-video-jobs" (page url title &optional format-id route validate))
(declare-function romacs-browser-video-formats "romacs-browser-video-jobs" (url callback &optional route))

(defgroup romacs-browser-video nil
  "Downloading videos playing in Romacs browser buffers."
  :group 'romacs-browser
  :prefix "romacs-browser-video-")

(defface romacs-browser-video-status
  '((t :inherit mode-line-emphasis))
  "Face for browser video status announcements."
  :group 'romacs-browser-video)

(defconst romacs-browser-video--poll-interval 2.0)
(defconst romacs-browser-video--snapshot-timeout 2.0)

(defun romacs-browser-video--set-hosts (symbol value)
  "Set SYMBOL to VALUE and sync timers on live browser buffers."
  (set-default symbol value)
  (when (fboundp 'romacs-browser-video--sync-all)
    (romacs-browser-video--sync-all)))

(defcustom romacs-browser-video-auto-hosts nil
  "Exact hostnames where playing videos download automatically.
Only exact host matches apply; subdomains are not matched.  Private
pages and sessions with `romacs-browser-download-prompt' set never
auto-download."
  :type '(repeat string)
  :set #'romacs-browser-video--set-hosts
  :group 'romacs-browser-video)

(defcustom romacs-browser-video-notify-hosts nil
  "Exact hostnames where a detected media source triggers a notice."
  :type '(repeat string)
  :set #'romacs-browser-video--set-hosts
  :group 'romacs-browser-video)

(defvar-local romacs-browser-video--notified nil)
(defvar-local romacs-browser-video--timer nil)
(defvar-local romacs-browser-video--polling nil)
(defvar-local romacs-browser-video--doc nil)
(defvar-local romacs-browser-video--attempted nil)
(defvar-local romacs-browser-video--pending nil)

;;;###autoload (autoload 'romacs-browser-video-map "romacs-browser-video" nil nil 'keymap)
(defvar romacs-browser-video-map
  (let ((map (make-sparse-keymap "Video")))
    (define-key map "d" #'romacs-browser-video-download)
    (define-key map "l" #'romacs-browser-video-choose)
    (define-key map "n" #'romacs-browser-video-toggle-notify)
    (define-key map "a" #'romacs-browser-video-toggle-auto)
    map)
  "Prefix keymap for browser video commands (`C-c C-v').")
(fset 'romacs-browser-video-map romacs-browser-video-map)

(romacs-mode-menu-annotate-default romacs-browser-video-map
  :description "Video" :exit-key "C-g" :group "Video"
  romacs-browser-video-download "Download video"
  romacs-browser-video-choose "Choose video and quality"
  romacs-browser-video-toggle-notify "Toggle source notices for host"
  romacs-browser-video-toggle-auto "Toggle auto-download for host")

;;;; Pure core: host rules, correlation, and sanitized labels

(defun romacs-browser-video--normalize-host (host)
  "Return exact normalized HOST, lowercased without trailing dots, or nil."
  (when (stringp host)
    (let* ((trimmed (string-trim (downcase host)))
           (bare (if (and (string-prefix-p "[" trimmed) (string-suffix-p "]" trimmed))
                     (substring trimmed 1 -1) trimmed))
           (clean (string-trim-right bare "\\.+")))
      (unless (or (string-empty-p clean) (string-prefix-p "." clean)) clean))))

(defun romacs-browser-video--parse-http (url)
  "Parse ordinary credential-free HTTP(S) URL with `url-parse', or nil."
  (when (and (stringp url) (not (string-match-p "[\x00-\x20\x7f]" url)))
    (let* ((u (url-generic-parse-url url)) (type (url-type u)))
      (when (and type (member (downcase type) '("http" "https"))
                 (not (url-user u)) (not (url-password u))
                 (romacs-browser-video--normalize-host (url-host u)))
        u))))

(defun romacs-browser-video--host (url)
  "Return exact normalized host of ordinary HTTP(S) URL, or nil."
  (when-let* ((u (romacs-browser-video--parse-http url)))
    (romacs-browser-video--normalize-host (url-host u))))

(defun romacs-browser-video--listed-p (host hosts)
  "Return non-nil if HOST matches an exact normalized entry in HOSTS."
  (when-let* ((norm (romacs-browser-video--normalize-host host)))
    (seq-some (lambda (e) (equal norm (romacs-browser-video--normalize-host e))) hosts)))

(defun romacs-browser-video--host-enabled-p (host)
  "Return non-nil if HOST allows automatic downloads."
  (romacs-browser-video--listed-p host romacs-browser-video-auto-hosts))

(defun romacs-browser-video--dedup-by-url (sources)
  "Return SOURCES deduplicated by `:url', keeping valid HTTP(S) entries."
  (let ((seen (make-hash-table :test #'equal)) (out nil))
    (seq-doseq (src sources)
      (let ((url (plist-get src :url)))
        (when (and (romacs-browser-video--parse-http url) (not (gethash url seen)))
          (puthash url t seen)
          (push src out))))
    (nreverse out)))

(defun romacs-browser-video--frame-manifests (frame sources)
  "Return deduplicated HLS/DASH manifests in FRAME from SOURCES."
  (romacs-browser-video--dedup-by-url
   (seq-filter (lambda (s) (and (equal (plist-get s :frame) frame)
                                (member (plist-get s :kind) '("hls" "dash"))))
               sources)))

(defun romacs-browser-video--match-playing (entry sources)
  "Match playing ENTRY against captured SOURCES.
Direct HTTP(S) requires an exact match; `blob:' requires one same-frame
manifest."
  (let ((frame (plist-get entry :frame)) (url (plist-get entry :url)))
    (cond ((not (stringp url)) '(:status none))
          ((string-prefix-p "blob:" url t)
           (let ((ms (romacs-browser-video--frame-manifests frame sources)))
             (pcase (length ms) (0 '(:status none)) (1 (list :status 'ok :source (car ms)))
                    (_ (list :status 'ambiguous :sources ms)))))
          ((romacs-browser-video--parse-http url)
           (if-let* ((exact (or (seq-find (lambda (s) (and (equal (plist-get s :frame) frame)
                                                           (equal (plist-get s :url) url)))
                                          sources)
                                (seq-find (lambda (s) (equal (plist-get s :url) url)) sources))))
               (list :status 'ok :source exact)
             '(:status none)))
          (t '(:status none)))))

(defun romacs-browser-video--source-route (source &optional auto)
  "Return jobs ROUTE for SOURCE (`nil', `page', or `site' when AUTO)."
  (when (member (plist-get source :kind) '("page" "frame"))
    (if auto 'site 'page)))

(defun romacs-browser-video--blob-fallback (playing top-url)
  "Return fallback source plist for a single playing blob, or nil."
  (let ((unique (let ((seen (make-hash-table :test #'equal)) (out nil))
                  (seq-doseq (e playing)
                    (let ((key (cons (plist-get e :frame) (plist-get e :url))))
                      (unless (gethash key seen)
                        (puthash key t seen)
                        (push e out))))
                  (nreverse out))))
    (when (= (length unique) 1)
      (let* ((entry (car unique)) (url (plist-get entry :url)))
        (when (and (not (plist-get entry :locationChanged))
                   (stringp url) (string-prefix-p "blob:" url t))
          (if (plist-get entry :main)
              (when (romacs-browser-video--parse-http top-url)
                (list :url top-url :kind "page" :playing t))
            (let ((frame-url (plist-get entry :frameUrl)))
              (when (romacs-browser-video--parse-http frame-url)
                (list :frame (plist-get entry :frame) :url frame-url :kind "frame" :playing t)))))))))

(defun romacs-browser-video--resolve-playing (snapshot)
  "Resolve SNAPSHOT's playing entries: `ok', `ambiguous', or `none'.
Prefers exact captured playback; falls back to main page or safe frame
URL only for a single playing `blob:' with no same-frame manifest."
  (let ((sources (plist-get snapshot :sources)) (playing (plist-get snapshot :playing))
        (resolved nil) (ambiguous nil))
    (seq-doseq (entry playing)
      (pcase (romacs-browser-video--match-playing entry sources)
        (`(:status ambiguous . ,_) (setq ambiguous t))
        (`(:status ok :source ,src) (push src resolved))))
    (let ((unique (romacs-browser-video--dedup-by-url (nreverse resolved))))
      (cond (ambiguous '(:status ambiguous))
            ((= (length unique) 1) (list :status 'ok :source (car unique)))
            ((> (length unique) 1) (list :status 'ambiguous :sources unique))
            ((when-let* ((fallback (romacs-browser-video--blob-fallback playing (plist-get snapshot :url))))
               (list :status 'ok :source fallback)))
            (t '(:status none))))))

(defun romacs-browser-video--all-candidates (snapshot)
  "Return traffic-first deduplicated candidates for SNAPSHOT.
Captured network sources (playing first, then other) always precede
embedded player frame and current page extractors."
  (let ((sources (plist-get snapshot :sources)) (top-url (plist-get snapshot :url))
        (playing-urls (make-hash-table :test #'equal))
        (playing-net nil) (other-net nil) (frames nil) (main-playing nil))
    (seq-doseq (entry (plist-get snapshot :playing))
      (when (plist-get entry :main) (setq main-playing t))
      (when-let* ((url (plist-get entry :url)) ((stringp url)))
        (if (string-prefix-p "blob:" url t)
            (dolist (m (romacs-browser-video--frame-manifests (plist-get entry :frame) sources))
              (puthash (plist-get m :url) t playing-urls))
          (puthash url t playing-urls)))
      (let ((furl (plist-get entry :frameUrl)))
        (when (and (not (plist-get entry :main)) (romacs-browser-video--parse-http furl)
                   (not (equal furl top-url)))
          (push (list :frame (plist-get entry :frame) :url furl :kind "frame" :playing t) frames))))
    (dolist (src (romacs-browser-video--dedup-by-url sources))
      (if (gethash (plist-get src :url) playing-urls)
          (push (append src '(:playing t)) playing-net)
        (push src other-net)))
    (romacs-browser-video--dedup-by-url
     (append (nreverse playing-net) (nreverse other-net) (nreverse frames)
             (when (romacs-browser-video--parse-http top-url)
               (list (append (list :url top-url :kind "page") (when main-playing '(:playing t)))))))))

(defun romacs-browser-video--sanitize-message (text)
  "Strip raw HTTP(S) and `blob:' URLs and control chars from TEXT."
  (let ((case-fold-search t))
    (string-trim
     (replace-regexp-in-string
      "[\x00-\x1f\x7f]+" " "
      (replace-regexp-in-string "\\(?:https?\\|blob\\):[^ \t\r\n\"')>]+" "[URL]" (or text ""))))))

(defun romacs-browser-video--source-label (index source)
  "Format a safe completion label for SOURCE at 1-based INDEX without full URLs."
  (let* ((u (romacs-browser-video--parse-http (plist-get source :url)))
         (host (or (and u (romacs-browser-video--normalize-host (url-host u))) "unknown"))
         (kind (plist-get source :kind))
         (playing (if (plist-get source :playing) "Playing · " "")))
    (pcase kind
      ("page" (format "%d. %sPage (%s)" index playing host))
      ("frame" (format "%d. %sEmbedded player (%s)" index playing host))
      (_ (let* ((base (file-name-nondirectory (string-trim-right (or (and u (car (url-path-and-query u))) "") "/+")))
                (tag (pcase kind ("hls" "HLS") ("dash" "DASH") (_ "Video"))))
           (format "%d. %s%s · %s (%s)" index playing tag (if (string-empty-p base) "stream" base) host))))))

(defun romacs-browser-video--format-choices (formats)
  "Build (LABEL . FORMAT-ID) alist from FORMATS, or nil when empty."
  (when (consp formats)
    (let ((seen (make-hash-table :test #'equal)) (choices (list (cons "Best (automatic)" nil))))
      (dolist (fmt formats)
        (let* ((id (plist-get fmt :id))
               (base (romacs-browser-video--sanitize-message (or (plist-get fmt :label) id)))
               (count (1+ (or (gethash base seen) 0))))
          (when (and (stringp id) (not (string-empty-p id)))
            (puthash base count seen)
            (push (cons (if (= count 1) base (format "%s [%d]" base count)) id) choices))))
      (and (> (length choices) 1) (nreverse choices)))))

;;;; Commands and per-buffer polling

(defun romacs-browser-video--private-p (&optional page)
  "Return non-nil if the current buffer or PAGE is private."
  (or romacs-browser-private-p
      (and (or page romacs-browser-page) (romacs-browser--private-page-p (or page romacs-browser-page)))))

(defun romacs-browser-video--assert-supported ()
  "Verify current buffer supports video commands; return (PAGE . STATE)."
  (when (romacs-browser-video--private-p)
    (user-error "Video downloads are not supported on private pages"))
  (let* ((page (or romacs-browser-page (user-error "This buffer shows no live page")))
         (state (ignore-errors (romacs-browser-page-state page))))
    (when (or (null state) (plist-get state :dead))
      (user-error "This buffer shows no live page"))
    (unless (romacs-browser-video--host (plist-get state :url))
      (user-error "Video downloads require an ordinary HTTP or HTTPS page"))
    (cons page state)))

(defun romacs-browser-video--fetch-snapshot (page)
  "Fetch `Romacs.video.sources' for PAGE, or signal `user-error'."
  (let ((snap (condition-case nil
                  (romacs-browser-call page "Romacs.video.sources" nil romacs-browser-video--snapshot-timeout)
                (error (user-error "Could not inspect video sources")))))
    (unless (and (listp snap) (romacs-browser-video--host (plist-get snap :url))
                 (integerp (plist-get snap :document)))
      (user-error "No valid video source snapshot from browser helper"))
    snap))

(defun romacs-browser-video--live-state (page expected-url doc)
  "Return live page state if buffer still shows PAGE at EXPECTED-URL and DOC."
  (when (and (not (romacs-browser-video--private-p page)) (eq romacs-browser-page page)
             (not (and romacs-browser-video--doc (eq (car romacs-browser-video--doc) page)
                       (< doc (cdr romacs-browser-video--doc)))))
    (when-let* ((state (ignore-errors (romacs-browser-page-state page)))
                ((not (plist-get state :dead)))
                ((equal (plist-get state :url) expected-url))
                ((romacs-browser-video--host expected-url)))
      state)))

(defun romacs-browser-video--mark-attempted (page doc url)
  "Record URL as attempted for (PAGE . DOC), resetting on document change."
  (unless (equal romacs-browser-video--doc (cons page doc))
    (setq romacs-browser-video--doc (cons page doc) romacs-browser-video--attempted nil))
  (cl-pushnew url romacs-browser-video--attempted :test #'equal))

(defun romacs-browser-video--read-choice (prompt alist)
  "Read a choice from ALIST with PROMPT without recording history."
  (let ((history-add-new-input nil))
    (assoc (completing-read prompt alist nil t nil t (caar alist)) alist)))

(defun romacs-browser-video--start-source (page doc source title format-id &optional auto top-url)
  "Mark SOURCE attempted and start its download with derived route."
  (let* ((url (plist-get source :url))
         (route (romacs-browser-video--source-route source auto))
         (validate (and (not auto) romacs-browser-download-prompt
                        (lambda (fresh)
                          (and (listp fresh)
                               (eql (plist-get fresh :document) doc)
                               (or (null top-url) (equal (plist-get fresh :url) top-url))
                               (romacs-browser-video--source-current-p source fresh))))))
    (romacs-browser-video--mark-attempted page doc url)
    (cond (validate (romacs-browser-video-start page url title format-id route validate))
          (route (romacs-browser-video-start page url title format-id route))
          (t (romacs-browser-video-start page url title format-id)))))

(defun romacs-browser-video--probe-formats (source callback)
  "Request available formats for SOURCE via CALLBACK with its route."
  (let ((url (plist-get source :url))
        (route (romacs-browser-video--source-route source nil)))
    (if route
        (romacs-browser-video-formats url callback route)
      (romacs-browser-video-formats url callback))))

(defun romacs-browser-video--manual-source (snap)
  "Return a download target from SNAP, or nil to let the user choose.
Prefer a matched media request.  A lone transfer needs no player event.
Only an explicit download can try the current page after a URL change."
  (let ((playing (length (plist-get snap :playing)))
        (match (plist-get (romacs-browser-video--resolve-playing snap) :source))
        (requests (romacs-browser-video--dedup-by-url (plist-get snap :sources))))
    (cond ((> playing 1) nil)
          ((and match (not (romacs-browser-video--source-route match))) match)
          (requests (and (zerop playing) (not (cdr requests)) (car requests)))
          (match match)
          (t (pcase (romacs-browser-video--all-candidates snap)
               (`(,only) only))))))

;;;###autoload
(defun romacs-browser-video-download ()
  "Download a detected video in best quality, asking if ambiguous."
  (interactive nil romacs-browser-mode)
  (pcase-let* ((`(,page . ,init-state) (romacs-browser-video--assert-supported))
               (before-url (plist-get init-state :url))
               (snap (romacs-browser-video--fetch-snapshot page))
               (snap-url (plist-get snap :url)) (snap-doc (plist-get snap :document))
               (state (or (and (equal snap-url before-url)
                               (romacs-browser-video--live-state page snap-url snap-doc))
                          (user-error "Page changed while inspecting video sources"))))
    (if-let* ((src (romacs-browser-video--manual-source snap)))
        (prog1 (romacs-browser-video--start-source page snap-doc src (plist-get state :title) nil nil snap-url)
          (message "%s" (propertize "Started video download" 'face 'romacs-browser-video-status)))
      (romacs-browser-video-choose))))

(defun romacs-browser-video--source-current-p (source snap)
  "Return non-nil if selected SOURCE still matches fresh snapshot SNAP."
  (let ((kind (plist-get source :kind))
        (frame (plist-get source :frame))
        (url (plist-get source :url)))
    (pcase kind
      ("page" (equal (plist-get snap :url) url))
      ("frame"
       (or (seq-some (lambda (p)
                       (and (equal (plist-get p :frame) frame)
                            (equal (plist-get p :frameUrl) url)))
                     (plist-get snap :players))
           (seq-some (lambda (p)
                       (and (not (plist-get p :main))
                            (equal (plist-get p :frame) frame)
                            (equal (plist-get p :frameUrl) url)))
                     (plist-get snap :playing))))
      (_ (seq-some (lambda (s)
                     (and (equal (plist-get s :frame) frame)
                          (equal (plist-get s :url) url)))
                   (plist-get snap :sources))))))

(defun romacs-browser-video--associated-playing-url (source snap)
  "Return active playback URL associated with chosen page/frame SOURCE, or nil."
  (let ((kind (plist-get source :kind)))
    (when (member kind '("page" "frame"))
      (pcase (romacs-browser-video--resolve-playing snap)
        (`(:status ok :source ,active)
         (let ((aframe (plist-get active :frame)) (aurl (plist-get active :url)))
           (cond ((equal kind "frame")
                  (and (equal aframe (plist-get source :frame)) aurl))
                 ((equal (plist-get active :kind) "page") aurl)
                 ((seq-some (lambda (p)
                              (and (plist-get p :main)
                                   (or (equal (plist-get p :frame) aframe)
                                       (equal (plist-get p :url) aurl))))
                            (plist-get snap :playing))
                  aurl))))))))

(defun romacs-browser-video--same-document-p (page expected-url expected-doc &optional source)
  "Revalidate PAGE still shows EXPECTED-URL, EXPECTED-DOC, and SOURCE."
  (when (romacs-browser-video--live-state page expected-url expected-doc)
    (let ((fresh (ignore-errors
                   (romacs-browser-call page "Romacs.video.sources" nil romacs-browser-video--snapshot-timeout))))
      (when (and (listp fresh)
                 (equal (plist-get fresh :url) expected-url)
                 (eql (plist-get fresh :document) expected-doc)
                 (or (null source) (romacs-browser-video--source-current-p source fresh)))
        (when-let* ((live (romacs-browser-video--live-state page expected-url expected-doc)))
          (cons live fresh))))))

(defun romacs-browser-video--on-formats (buf token source assoc-url formats)
  "Handle async FORMATS reply for BUF's TOKEN, SOURCE, and ASSOC-URL."
  (when (and (buffer-live-p buf) (not (nth 3 token)))
    (with-current-buffer buf
      (if (not (eq romacs-browser-video--pending token))
          (message "Page changed; video download canceled")
        (unwind-protect
            (pcase-let* ((`(,page ,snap-url ,snap-doc . ,_) token)
                         (live (romacs-browser-video--same-document-p page snap-url snap-doc source)))
              (if (not (and live (eq romacs-browser-video--pending token)))
                  (unless (nth 3 token) (message "Page changed; video download canceled"))
                (if-let* ((choices (romacs-browser-video--format-choices formats)))
                    (when-let* ((picked (condition-case nil (romacs-browser-video--read-choice "Video quality: " choices)
                                          (quit nil))))
                      (let ((now (and (eq romacs-browser-video--pending token)
                                      (romacs-browser-video--same-document-p page snap-url snap-doc source))))
                        (if (not (and now (eq romacs-browser-video--pending token)))
                            (unless (nth 3 token) (message "Page changed; video download canceled"))
                          (when (and assoc-url (equal assoc-url (romacs-browser-video--associated-playing-url source (cdr now))))
                            (romacs-browser-video--mark-attempted page snap-doc assoc-url))
                          (romacs-browser-video--start-source page snap-doc source (plist-get (car now) :title) (cdr picked) nil snap-url)
                          (message "%s" (propertize "Started video download" 'face 'romacs-browser-video-status)))))
                  (message "Could not load video formats"))))
          (when (eq romacs-browser-video--pending token) (setq romacs-browser-video--pending nil)))))))

(defun romacs-browser-video--pick-source (candidates)
  "Prompt for one source from CANDIDATES using sanitized labels."
  (let ((i 0))
    (cdr (romacs-browser-video--read-choice
          "Video source: "
          (mapcar (lambda (s) (setq i (1+ i)) (cons (romacs-browser-video--source-label i s) s))
                  candidates)))))

;;;###autoload
(defun romacs-browser-video-choose ()
  "Choose a detected video source and quality on this page to download."
  (interactive nil romacs-browser-mode)
  (pcase-let* ((`(,page . ,init-state) (romacs-browser-video--assert-supported))
               (buf (current-buffer))
               (before-url (plist-get init-state :url))
               (token (list page before-url nil nil))
               (handed-off nil))
    (when romacs-browser-video--pending
      (setcar (nthcdr 3 romacs-browser-video--pending) t))
    (setq romacs-browser-video--pending token)
    (unwind-protect
        (let* ((snap (romacs-browser-video--fetch-snapshot page))
               (snap-url (plist-get snap :url)) (snap-doc (plist-get snap :document))
               (candidates (romacs-browser-video--all-candidates snap)))
          (unless (and (buffer-live-p buf) (eq (current-buffer) buf)
                       (equal snap-url before-url)
                       (eq romacs-browser-video--pending token)
                       (romacs-browser-video--live-state page snap-url snap-doc))
            (user-error "Page changed while inspecting video sources"))
          (setcar (cdr token) snap-url)
          (setcar (cddr token) snap-doc)
          (unless candidates (user-error "No video sources found on this page"))
          (let* ((prompted (> (length candidates) 1))
                 (selected (if prompted (romacs-browser-video--pick-source candidates) (car candidates)))
                 (checked (and (eq romacs-browser-video--pending token)
                               (if prompted
                                   (romacs-browser-video--same-document-p page snap-url snap-doc selected)
                                 (and (romacs-browser-video--live-state page snap-url snap-doc)
                                      (cons nil snap)))))
                 (assoc-url (and checked (romacs-browser-video--associated-playing-url selected (cdr checked)))))
            (unless (and checked (eq romacs-browser-video--pending token))
              (user-error "Page changed while choosing video source"))
            (setq handed-off t)
            (message "Loading video formats...")
            (romacs-browser-video--probe-formats
             selected (lambda (formats) (romacs-browser-video--on-formats buf token selected assoc-url formats)))))
      (unless handed-off
        (when (buffer-live-p buf)
          (with-current-buffer buf
            (when (eq romacs-browser-video--pending token) (setq romacs-browser-video--pending nil))))))))

(defun romacs-browser-video--toggle-host (option label)
  "Toggle this page's hostname in OPTION and report LABEL."
  (let* ((state (cdr (romacs-browser-video--assert-supported)))
         (host (romacs-browser-video--host (plist-get state :url)))
         (hosts (symbol-value option))
         (enabled (not (romacs-browser-video--listed-p host hosts))))
    (set option (if enabled (cons host hosts)
                  (seq-remove (lambda (e) (equal host (romacs-browser-video--normalize-host e))) hosts)))
    (romacs-browser-video--sync-all)
    (message "%s" (propertize
                   (format "%s %s for %s%s" label (if enabled "enabled" "disabled") host
                           (if (and enabled (eq option 'romacs-browser-video-auto-hosts)
                                    romacs-browser-download-prompt)
                               " (paused while download prompting is on)" ""))
                   'face 'romacs-browser-video-status))))

;;;###autoload
(defun romacs-browser-video-toggle-notify ()
  "Toggle media source notices for this exact host."
  (interactive nil romacs-browser-mode)
  (romacs-browser-video--toggle-host 'romacs-browser-video-notify-hosts "Media source notices"))

;;;###autoload
(defun romacs-browser-video-toggle-auto ()
  "Toggle automatic video downloads on playback for this exact host."
  (interactive nil romacs-browser-mode)
  (romacs-browser-video--toggle-host 'romacs-browser-video-auto-hosts "Auto video download"))

(defun romacs-browser-video--cancel-timer ()
  "Cancel this buffer's automatic video poll timer if active."
  (when romacs-browser-video--timer
    (cancel-timer romacs-browser-video--timer)
    (setq romacs-browser-video--timer nil)))

(defun romacs-browser-video--eligible-p ()
  "Return non-nil when the current browser buffer should keep its poll timer."
  (and (or romacs-browser-video-auto-hosts romacs-browser-video-notify-hosts) romacs-browser-page
       (not (romacs-browser-video--private-p romacs-browser-page))
       (when-let* ((state (ignore-errors (romacs-browser-page-state romacs-browser-page)))
                   ((not (plist-get state :dead)))
                   (host (romacs-browser-video--host (plist-get state :url))))
         (or (romacs-browser-video--host-enabled-p host)
             (romacs-browser-video--listed-p host romacs-browser-video-notify-hosts)))))

(defun romacs-browser-video--sync-buffer ()
  "Ensure this buffer has one poll timer iff it is eligible."
  (if (romacs-browser-video--eligible-p)
      (unless (or romacs-browser-video--timer romacs-browser-video--polling)
        (add-hook 'kill-buffer-hook #'romacs-browser-video--reset nil t)
        (add-hook 'change-major-mode-hook #'romacs-browser-video--reset nil t)
        (setq romacs-browser-video--timer
              (run-with-timer romacs-browser-video--poll-interval nil
                              #'romacs-browser-video--poll-buffer (current-buffer))))
    (romacs-browser-video--cancel-timer)))

(defun romacs-browser-video--sync-all ()
  "Sync poll timers across all live browser buffers."
  (maphash (lambda (_page buf)
             (when (buffer-live-p buf) (with-current-buffer buf (romacs-browser-video--sync-buffer))))
           romacs-browser--buffers))

(defun romacs-browser-video--notices-p (url)
  "Whether the selected page at URL should display source notices."
  (and (eq (current-buffer) (window-buffer (selected-window)))
       (romacs-browser-video--listed-p (romacs-browser-video--host url) romacs-browser-video-notify-hosts)))

(defun romacs-browser-video--maybe-notify (page before-url snap)
  "Announce a detected source once per selected document after checking PAGE."
  (let ((doc (plist-get snap :document)))
    (when (and (integerp doc) (equal before-url (plist-get snap :url))
               (not (equal romacs-browser-video--notified (cons page doc)))
               (romacs-browser-video--notices-p before-url)
               (romacs-browser-video--live-state page before-url doc)
               (or (> (length (plist-get snap :playing)) 0)
                   (seq-some (lambda (s) (romacs-browser-video--parse-http (plist-get s :url)))
                             (plist-get snap :sources))))
      (setq romacs-browser-video--notified (cons page doc))
      (message "%s" (concat (propertize "Media source detected" 'face 'success)
                            (substitute-command-keys "\nDownload  \\[romacs-browser-video-download]"))))))

(defun romacs-browser-video--poll-page ()
  "Inspect an eligible page once for notices and automatic downloads."
  (let* ((page romacs-browser-page)
         (url (plist-get (ignore-errors (romacs-browser-page-state page)) :url)))
    (when (and (not romacs-browser-video--pending)
               (or (romacs-browser-video--notices-p url)
                   (and (not romacs-browser-download-prompt)
                        (romacs-browser-video--host-enabled-p (romacs-browser-video--host url)))))
      (let ((buffer (current-buffer))
            (snap (ignore-errors
                    (romacs-browser-call page "Romacs.video.sources" nil romacs-browser-video--snapshot-timeout))))
        (when (and snap (eq buffer (current-buffer)) (buffer-live-p buffer)
                   (not romacs-browser-video--pending))
          (romacs-browser-video--maybe-notify page url snap)
          (romacs-browser-video--maybe-auto-start page url snap))))))

(defun romacs-browser-video--poll-buffer (buffer)
  "Poll BUFFER once and reschedule while eligible."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq romacs-browser-video--timer nil)
      (unless romacs-browser-video--polling
        (setq romacs-browser-video--polling t)
        (unwind-protect
            (when (romacs-browser-video--eligible-p)
              (romacs-browser-video--poll-page))
          (when (buffer-live-p buffer)
            (with-current-buffer buffer
              (setq romacs-browser-video--polling nil)
              (romacs-browser-video--sync-buffer))))))))

(defun romacs-browser-video--maybe-auto-start (page before-url snap)
  "Revalidate PAGE, BEFORE-URL, consent, and SNAP, then auto-start if due."
  (let* ((snap-url (plist-get snap :url)) (snap-doc (plist-get snap :document))
         (snap-host (romacs-browser-video--host snap-url))
         (state (and (not romacs-browser-video--pending)
                     (not romacs-browser-download-prompt)
                     (integerp snap-doc) (equal snap-url before-url)
                     (romacs-browser-video--host-enabled-p snap-host)
                     (romacs-browser-video--live-state page snap-url snap-doc))))
    (when state
      (unless (equal romacs-browser-video--doc (cons page snap-doc))
        (setq romacs-browser-video--doc (cons page snap-doc) romacs-browser-video--attempted nil))
      (pcase (romacs-browser-video--resolve-playing snap)
        (`(:status ok :source ,src)
         (let ((url (plist-get src :url)))
           (unless (member url romacs-browser-video--attempted)
             (condition-case err
                 (romacs-browser-video--start-source page snap-doc src (plist-get state :title) nil t)
               (error (message "Auto video download failed: %s"
                               (romacs-browser-video--sanitize-message (error-message-string err))))))))))))

(defun romacs-browser-video--on-event (_page type plist)
  "Update this buffer's video state and timer in O(1) on event TYPE with PLIST."
  (pcase type
    ((or 'crashed 'dead 'closed 'start-failed)
     (romacs-browser-video--reset))
    ('load-finished
     (romacs-browser-video--sync-buffer))
    ('state
     (when (and romacs-browser-video--pending
                (plist-get plist :url)
                (not (equal (plist-get plist :url) (nth 1 romacs-browser-video--pending))))
       (setq romacs-browser-video--pending nil))
     (romacs-browser-video--sync-buffer))))

(defun romacs-browser-video--reset ()
  "Forget this page's video state and cancel its poll timer."
  (setq romacs-browser-video--pending nil
        romacs-browser-video--notified nil
        romacs-browser-video--doc nil
        romacs-browser-video--attempted nil)
  (romacs-browser-video--cancel-timer))

(provide 'romacs-browser-video)
;;; romacs-browser-video.el ends here
