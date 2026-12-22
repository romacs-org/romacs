## Observable by a user

| # | mechanism | GNU | romacs | why |
|---|---|---|---|---|
| LISP-REMOTE-DIRS-FIRST | Where `--group-directories-first` puts a symbolic link to a directory when the listed directory is remote (`ls-lisp-handle-switches`, `lisp/files/ls-lisp.el`) | The remote host's `ls` lists it among the directories, and `ls-lisp` asks `file-directory-p` of each link's target. | It is listed among the files; local directories are as in GNU. `test/romacs/lisp/romacs-remote-tests.el` | **User-observable:** the order of links in a remote Dired buffer with that switch. Each target would be a round trip the main VM waits for: 200 links took 204 requests, now 4. | <!-- symbols: ls-lisp-handle-switches, insert-directory -->
