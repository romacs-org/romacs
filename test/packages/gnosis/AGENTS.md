# test/packages/gnosis
Tests of the Gnosis package in `lisp/packages/gnosis/`.

## Tests
Batch runs skip the tests that need a graphical frame. Run these before
submitting a change to the review or answer interface:

```sh
tools/romacs-headless start --id NAME --binary BINARY --worktree .
tools/romacs-headless eval --id NAME '(progn
  (dolist (dir (list "lisp/packages/gnosis" "test/packages/gnosis"))
    (add-to-list (quote load-path) (expand-file-name dir "ROOT")))
  (require (quote ert))
  (load "gnosis-test-agent-review")
  (load "gnosis-test-campaign-authoring"))'
tools/romacs-headless keys --id NAME --keys 'M-x ert RET RET'
tools/romacs-headless eval --id NAME '(with-current-buffer "*ert*" (buffer-string))'
tools/romacs-headless stop --id NAME
```

- `ROOT` is the absolute path of the worktree. Read the results once the run
  has ended. It should report no skipped tests.
- Start them from a key press as above. Gnosis refuses to start a review
  from a timer or a direct `eval`.
