## Observable by a package

| # | mechanism | GNU | romacs | why |
|---|---|---|---|---|
| LISP-LATE-PROCESS-OUTPUT | Diff and Comint output after buffer closure | In pinned GNU, `diff-process-filter`, the asynchronous Diff sentinel and `comint-redirect-filter` select the process buffer directly. Selecting a missing buffer signals. | Romacs skips output when that buffer is gone. Diff still deletes temporary inputs. Comint checks the buffer again before echoing after redirection hooks. | Closing the destination should leave other buffers alone and allow cleanup to finish. See `test/romacs/lisp/diff-process-tests.el` and `test/romacs/lisp/comint-redirect-filter-tests.el`. | <!-- symbols: diff-process-filter, diff-no-select, comint-redirect-filter -->
