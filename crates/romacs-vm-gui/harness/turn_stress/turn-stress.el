;;; turn-stress.el --- A competing turn at every wait -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Lisp should see turns as if they ran one after the other.  A pair of
;; operations A and B is run both ways round first: A then B, B then A.
;; Those outcomes are the only right ones.  Then A runs again with B, a turn
;; of its own, let in at A's first wait, then at its second, until A has no
;; more.  An outcome neither order gives is a violation, and the number of
;; the wait it came from replays it.  A pair that never waits, that fails on
;; its own, or whose B gets no turn at a wait is untested there: no pass.
;; Only a pair said to be `atomic' may never wait: that is why it is right.
;;
;; It runs in a session whose host parks turns: `turn_stress_live.py'.

;;; Code:
(require 'cl-lib)

(defconst turn-stress-waits
  '(make-temp-file make-temp-file-internal directory-files directory-files-and-attributes file-attributes
    file-name-completion file-name-all-completions call-process call-process-region
    accept-process-output sleep-for)
  "Functions a turn may wait in.  A slow disk parks the file calls; here
each of them parks, before its work and after it.")

(defvar turn-stress-results nil "What each pair came to, newest first; `done' at the end.")

;; Bindings leave with the turn that made them, so B does not see these.
(defvar turn-stress--in-a nil "Bound in A's turn, but not while it lets B in.")
(defvar turn-stress--inside nil "Bound in all of A's turn: B sees it only if it runs nested in A.")

(defvar turn-stress--chosen 0 "The number of A's wait that lets B in.")
(defvar turn-stress--count 0 "How many waits A has come to.")
(defvar turn-stress--where nil "The wait that let B in.")
(defvar turn-stress--rival nil "B, as a function of no argument.")
(defvar turn-stress--began nil "Whether B has begun.")
(defvar turn-stress--missed nil "Whether the wait that let B in ended before B began.")
(defvar turn-stress--answer nil "How B ended, nil until it has.")

(defun turn-stress--run (function)
  "Call FUNCTION.  Return `ok', or the signal it ended with."
  (condition-case err (progn (funcall function) 'ok) ((error quit) (list 'signal err))))

(defun turn-stress--park ()
  "Give the host the turn for a moment.
A child's wait parks; `sleep-for' runs due timers in this same turn."
  ;; The child must not belong to a buffer the pair may kill.
  (with-current-buffer (get-buffer-create " *turn-stress*")
    (call-process "sleep" nil nil nil "0.01")))

(defun turn-stress--wait (when name)
  "A may wait here, WHEN NAME works: let B in if this is the chosen wait."
  (when turn-stress--in-a
    (let ((turn-stress--in-a nil))
      (when (= (cl-incf turn-stress--count) turn-stress--chosen)
        (setq turn-stress--where (list when name))
        (run-with-timer 0 nil (lambda ()
                                (setq turn-stress--began t)
                                (setq turn-stress--answer
                                      (if turn-stress--inside 'nested (turn-stress--run turn-stress--rival)))))
        (save-match-data
          ;; B may itself wait for a buffer A holds: it goes on once A ends.
          (cl-loop repeat 12 until turn-stress--answer do (turn-stress--park)))
        (setq turn-stress--missed (not turn-stress--began))))))

(defun turn-stress--around (name)
  (lambda (function &rest args)
    (if (not turn-stress--in-a) (apply function args)
      (turn-stress--wait 'before name)
      (prog1 (let ((turn-stress--in-a nil)) (apply function args))
        (turn-stress--wait 'after name)))))

(defun turn-stress--once (test then &optional tries)
  "Call THEN once TEST holds, looking from a new turn each time."
  (cond ((funcall test) (funcall then))
        ((> (or tries 0) 2500) (error "A turn of the pair never ended"))
        (t (run-with-timer 0.004 nil #'turn-stress--once test then (1+ (or tries 0))))))

(defun turn-stress--trial (setup a b chosen observe then)
  "After SETUP run A, with B let in at its CHOSEN wait, else after it.
Call THEN with the outcome and the wait that let B in, nil if none did."
  (let ((state (funcall setup)) (ended nil))
    (setq turn-stress--chosen chosen turn-stress--count 0 turn-stress--where nil turn-stress--answer nil
          turn-stress--began nil turn-stress--missed nil
          turn-stress--rival (lambda () (funcall b state)))
    (run-with-timer 0 nil (lambda ()
                            (let ((turn-stress--in-a t) (turn-stress--inside t))
                              (setq ended (turn-stress--run (lambda () (funcall a state)))))))
    (turn-stress--once
     (lambda () ended)
     (lambda ()
       (unless turn-stress--where (setq turn-stress--answer (turn-stress--run turn-stress--rival)))
       (turn-stress--once
        (lambda () turn-stress--answer)
        (lambda () (funcall then (list :state (funcall observe state) :a ended :b turn-stress--answer)
                            turn-stress--where)))))))

(defun turn-stress--waits (pair right wait bad untested then)
  "Let B in at WAIT of PAIR's A and at each later one; tell THEN the result.
RIGHT are the outcomes of the two orders, BAD the violations found, and
UNTESTED why some of the pair shows nothing."
  (pcase-let ((`(,name ,setup ,a ,b ,observe . ,atomic) pair))
    (turn-stress--trial
     setup a b wait observe
     (lambda (outcome where)
       (cond ((null where)
              (funcall then (list :pair name :waits (1- wait) :right right
                                  :violations (nreverse bad)
                                  :untested (if (and (= wait 1) (not atomic)) (cons 'never-waits untested) (nreverse untested)))))
             (t (cond ((eq (plist-get outcome :b) 'nested) (push (list 'nested wait where) untested))
                      (turn-stress--missed (push (list 'no-turn wait where) untested))
                      ((not (member outcome right)) (push (list :wait wait :at where :outcome outcome) bad)))
                (turn-stress--waits pair right (1+ wait) bad untested then)))))))

(defun turn-stress--check (pair then)
  "Check PAIR and call THEN with what it came to."
  (pcase-let ((`(,_ ,setup ,a ,b ,observe) pair))
    (turn-stress--trial
     setup a b 0 observe
     (lambda (a-first _)
       (turn-stress--trial
        setup b a 0 observe
        (lambda (b-first _)
          ;; There A ran as the second of the two.
          (cl-rotatef (plist-get b-first :a) (plist-get b-first :b))
          (let ((right (delete-dups (list a-first b-first))))
            (turn-stress--waits
             pair right 1 nil
             (cl-loop for outcome in right
                      unless (and (eq (plist-get outcome :a) 'ok) (eq (plist-get outcome :b) 'ok))
                      collect (list 'fails-alone outcome))
             then))))))))

(defun turn-stress--check-all (pairs)
  (if (null pairs) (push 'done turn-stress-results)
    (turn-stress--check (car pairs) (lambda (result)
                                      (push result turn-stress-results)
                                      (turn-stress--check-all (cdr pairs))))))

(defun turn-stress-start (pairs)
  "Check each of PAIRS, (NAME SETUP A B OBSERVE [atomic]), in turns of their own.
SETUP makes the state A, B and OBSERVE are called with.  What OBSERVE
returns, and how A and B end, is the outcome.  State that another turn must
see is global, never a `let' around the pair.  See `turn-stress-results'."
  (setq turn-stress-results nil)
  (dolist (name turn-stress-waits)
    (advice-add name :around (turn-stress--around name) '((name . turn-stress))))
  (run-with-timer 0 nil #'turn-stress--check-all pairs))

(provide 'turn-stress)
;;; turn-stress.el ends here
