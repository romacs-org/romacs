;;; romacs-agent-log-stream.el --- A streamed reply's text  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The text a stream puts at a chat's end (romacs-agent-log-blocks.el):
;; its line breaks held and parted, thinking's marks, and blank lines
;; kept in fenced code and parted to one elsewhere.
;; Also retains the raw rolling tail of a streaming command.

;;; Code:

(require 'cl-lib)

(require 'romacs-agent-glyphs)
(require 'romacs-agent-log-core)
(require 'romacs-agent-log-faces)
(require 'romacs-markdown)

(defconst romacs-agent-log--breaks (make-string 64 ?\n)
  "A block of line breaks to skip at once in long runs.")

(defun romacs-agent-log--stream-split (text)
  "TEXT as (LEAD BODY TRAIL): the count of line breaks before its body,
its body, and the count after."
  (let* ((size (length text))
         (lead (or (string-match-p "[^\n]" text) size))
         (end size)
         (span (length romacs-agent-log--breaks)))
    (while (and (> (- end lead) span)
                (eq t (compare-strings text (- end span) end romacs-agent-log--breaks nil nil)))
      (setq end (- end span)))
    (while (and (> end lead) (= (aref text (1- end)) ?\n))
      (setq end (1- end)))
    (list lead (substring text lead end) (- size end))))

(defun romacs-agent-log--whole-lines (text)
  "TEXT as (LINES . REST): its whole lines without their last newline, nil
if none ended, and the start of a line after them."
  (if-let* ((cut (string-match-p "\n[^\n]*\\'" text)))
      (cons (substring text 0 cut) (substring text (1+ cut)))
    (cons nil text)))

(defun romacs-agent-log--thinking-marks (body opens)
  "BODY, thinking, in its face, each paragraph after its first opened with
the mark, its first too if it OPENS one: none reads as the answer."
  (let* ((icon (romacs-agent-glyph 'thinking)) (mark (concat icon " "))
         (hang (romacs-agent-glyph-hang mark)) (at (if opens (list 0)))
         (text (concat (if opens mark "")
                       ;; A paragraph's later lines hang under its first's words.
                       (replace-regexp-in-string "\n\n?" (lambda (breaks) (concat breaks (if (= (length breaks) 2) mark hang)))
                                                 body t t)))
         (start 0))
    (while (setq start (string-search "\n\n" text start)) (push (cl-incf start 2) at))
    (setq text (propertize text 'face 'romacs-agent-log-thinking))
    (dolist (from at text)
      (put-text-property from (+ from (length icon)) 'face 'romacs-agent-log-thinking-mark text))))

(defun romacs-agent-log--stream-chunk (kind first held body)
  "What BODY, a stream's text of KIND, puts at its end after HELD line
breaks; its FIRST text, the entry's start, has none before it.  Thinking
keeps at most one blank line between paragraphs.  Text keeps its breaks:
its fenced code may hold more, and `romacs-agent-log--part-paragraphs'
parts the rest once in the transcript."
  (let* ((thinking (eq kind 'thinking))
         (parted (cond (first "")
                       ;; A thinking paragraph's line goes on under its words.
                       ((and thinking (= held 1))
                        (concat "\n" (romacs-agent-glyph-hang (concat (romacs-agent-glyph 'thinking) " "))))
                       (thinking (make-string (min held 2) ?\n))
                       (t (make-string held ?\n))))
         (chunk (concat parted (if thinking
                                   (romacs-agent-log--thinking-marks
                                    (replace-regexp-in-string "\n\n\n+" "\n\n" body)
                                    (or first (>= held 2)))
                                 body))))
    (when first (put-text-property 0 1 'romacs-agent-log-entry kind chunk))
    chunk))

(defun romacs-agent-log--fenced-code (from end)
  "The fenced code blocks of FROM..END, read as Markdown from FROM, a
block's start, as (START . STOP) each, the last first, and where END
is (`romacs-agent-log-stream-fence'): `out' of fenced code, in an open
fence its depth, or nil when its last line may open or close a fence."
  (let ((code nil) (at 'out))
    (pcase-dolist (`(,kind ,start ,stop . ,plist) (romacs-markdown-blocks from end))
      ;; Fenced: its code after its opening fence.
      (when (and (eq kind 'code) (< start (car (plist-get plist :body))))
        (push (cons start stop) code)
        ;; It reaches the end: open, unless what follows its code, a
        ;; last line not read as code, may close it.
        (when (= stop end)
          (setq at (and (< (car (plist-get plist :body)) stop)
                        (not (string-match-p "[`~]" (buffer-substring-no-properties
                                                      (cdr (plist-get plist :body)) stop)))
                        (plist-get plist :depth))))))
    (cons code at)))

(defun romacs-agent-log--part-paragraphs (stream beg end)
  "Leave at most one blank line between paragraphs in BEG..END, text just
streamed into STREAM: its fenced code keeps every blank line, as
written.  It is read as Markdown only for such a run after what may
open or close a fence, three fence marks or, in a fence in a list or
quote, a line not indented."
  (save-excursion
    (save-restriction
      (widen)
      (goto-char (max (point-min) (- beg 2)))
      (when (or (re-search-forward "```\\|~~~" end t)
                (and (natnump (romacs-agent-log-stream-fence stream)) (> (romacs-agent-log-stream-fence stream) 0)
                     (progn (goto-char beg) (re-search-forward "\n[^ \t\n]" end t))))
        (setf (romacs-agent-log-stream-fence stream) nil))
      (let ((runs nil))
        (goto-char beg)
        (while (re-search-forward "\n\n\n+" end t)
          (push (cons (match-beginning 0) (match-end 0)) runs))
        (when runs
          (let* ((fence (romacs-agent-log-stream-fence stream))
                 ;; Code, the last first: known, all of BEG..END or none.
                 (code (if fence
                           (and (natnump fence) (list (cons beg end)))
                         (pcase-let ((`(,blocks . ,at) (romacs-agent-log--fenced-code
                                                        (or romacs-agent-log-faces--current
                                                            (romacs-agent-log-stream-start stream))
                                                        end)))
                           (setf (romacs-agent-log-stream-fence stream) at)
                           blocks))))
            ;; The last first: a run let go moves none before it, and
            ;; the code before it is what is left of CODE.
            (pcase-dolist (`(,run . ,stop) runs)
              ;; The run's first blank line, in code or not.
              (while (and code (> (caar code) (1+ run))) (pop code))
              (unless (and code (<= (1+ run) (cdar code)))
                (delete-region (+ run 2) stop)))))))))

;;; Rolling command output

(defun romacs-agent-log--live-clip (str)
  "Keep at most the trailing 64K of STR."
  (if (> (length str) 65536) (substring str (- (length str) 65536)) str))

(defun romacs-agent-log--live-state (block limit)
  "Return BLOCK's rolling-tail state vector sized for at least LIMIT lines.
State is [RING WRITE FILL PARTIAL ENDS-NL OFFS]."
  (let ((cur (romacs-agent-log-call-streamed block)) (cap (max 64 limit)))
    (cond
     ((and (vectorp cur) (>= (length (aref cur 0)) cap)) cur)
     ((vectorp cur)
      (let* ((old (aref cur 0)) (ocap (length old)) (w (aref cur 1)) (fill (aref cur 2))
             (ring (make-vector cap nil)))
        (dotimes (k fill) (aset ring k (aref old (% (+ w (- ocap fill) k) ocap))))
        (aset cur 0 ring) (aset cur 1 (% fill cap)) (aset cur 5 (make-vector (1+ cap) nil))
        cur))
     (t (let ((st (vector (make-vector cap nil) 0 0 "" nil (make-vector (1+ cap) nil))))
          (when (stringp cur) (romacs-agent-log--live-push st cur))
          (setf (romacs-agent-log-call-streamed block) st))))))

(defun romacs-agent-log--live-push (st text)
  "Advance rolling-tail state ST by TEXT; return the newline count in TEXT."
  (let* ((ring (aref st 0)) (cap (length ring)) (offs (aref st 5)) (cap1 (1+ cap))
         (n 0) (pos 0) (nl nil))
    (while (setq nl (string-search "\n" text pos))
      (aset offs (% n cap1) nl) (setq n (1+ n) pos (1+ nl)))
    (if (zerop n)
        (when (> (length text) 0)
          (aset st 3 (romacs-agent-log--live-clip (concat (aref st 3) text)))
          (aset st 4 nil))
      (let ((w (if (> n cap) 0 (aref st 1))) (fill (if (> n cap) 0 (aref st 2)))
            (start (max 0 (- n cap))))
        (cl-loop for i from start below n
                 for end = (aref offs (% i cap1))
                 for line = (if (zerop i) (concat (aref st 3) (substring text 0 end))
                              (substring text (1+ (aref offs (% (1- i) cap1))) end))
                 do (aset ring w (romacs-agent-log--live-clip line))
                    (setq w (% (1+ w) cap) fill (min cap (1+ fill))))
        (let* ((tail-beg (1+ (aref offs (% (1- n) cap1)))) (ends-nl (= tail-beg (length text))))
          (aset st 1 w) (aset st 2 fill)
          (aset st 3 (if ends-nl "" (romacs-agent-log--live-clip (substring text tail-beg))))
          (aset st 4 ends-nl))))
    n))

(defun romacs-agent-log--live-shown (st limit)
  "Return up to LIMIT most recent lines from ST within a 64K total char cap."
  (when (> limit 0)
    (let* ((ring (aref st 0)) (cap (length ring)) (w (aref st 1)) (fill (aref st 2))
           (ends-nl (aref st 4)) (take (min fill (if ends-nl limit (1- limit))))
           (out (unless ends-nl (list (aref st 3))))
           (budget (if ends-nl 65535 (- 65536 (length (aref st 3))))) (k 0))
      (while (and (< k take) (> budget 0))
        (when out (setq budget (1- budget)))
        (let* ((line (aref ring (% (+ w cap -1 (- k)) cap))) (len (length line)))
          (if (<= len budget) (progn (push line out) (setq budget (- budget len)))
            (push (substring line (- len budget)) out) (setq budget 0)))
        (setq k (1+ k)))
      out)))

(provide 'romacs-agent-log-stream)
;;; romacs-agent-log-stream.el ends here
