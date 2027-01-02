# Find a Lisp library

Start with what you want to do. Each directory groups the libraries that
do that job, wherever the code first came from.

| I want to… | Look in |
| --- | --- |
| Open, save or browse files | [files](files/) and [remote files](files/remote/) |
| Change text or switch buffers | [editing](editing/) and [buffers](editing/buffers/) |
| Find text or complete a name | [search](search/) and [completion](completion/) |
| Bind a key or use modal editing | [keys](keys/) and [evil](evil/) |
| Draw a window, menu or theme | [ui](ui/) |
| Find something to read or watch | [library](library/) |
| Write notes or read documents | [org](org/), [text](text/) and [documents](documents/) |
| Work with dates or numbers | [calendar](calendar/) and [calculator](calculator/) |
| Edit code or parse a language | [languages](languages/) and [tree-sitter](languages/treesit/) |
| Build a project or review changes | [projects](projects/) and [vc](vc/) |
| Keep a project research journal | [research](research/) |
| Read help or run Lisp | [help](help/) and [elisp](elisp/) |
| Talk to an agent or run a shell | [agents](agents/) and [terminal](terminal/) |
| Read mail, browse the web or sign in | [mail](mail/), [browser](browser/) and [passwords](passwords/) |
| Handle scripts, input methods or character sets | [international](international/) |
| Read data or draw images | [data](data/) and [graphics](graphics/) |
| Start, configure or restore the editor | [session](session/) and [config](config/) |
| Use the OS, external services or the network | [system](system/), [services](services/) and [network](network/) |

For example, [dired.el](files/dired.el) and [romacs-dired-media.el](files/romacs-dired-media.el)
both live in [files](files/). Use `M-x find-library` to open a library by name.

Two directories have special loading rules. [packages](packages/) holds
bundled packages. [vm](vm/) holds the Lisp parts of VM primitives, which
the machine reads directly.

[The manifest](bundled.json) defines the search order. [The contributor
guide](AGENTS.md) explains how to add a library.

## Review a package from the command line

Pass related files together so the checker can resolve calls across them.

```sh
romacs-vm-gui -Q --batch -l romacs-lint-package -f romacs-lint-package-batch foo.el foo-extra.el
```

The command reads local UTF-8 files as data. It never visits the files,
loads the package or expands its macros. It uses `romacs-lint-sources`,
including the direct dependency lookup described below.

Each diagnostic gives the path and the line of the call it is about, or
the starting line of the enclosing top-level form. Repeated advice lists additional lines. Unknown calls
with specific guidance, such as `make-thread`, get that guidance in full.
The summary counts other undefined references and unexpanded macro uses
separately. Either can leave code unchecked.

Exit status is 0 for a completed review with no errors (warnings and
hints are advisory), 1 for analysis errors such as a wrong argument count,
and 2 for missing arguments or input the checker could not read or index.
Reader errors still allow checks on earlier forms and other files.

## Check a draft against this machine

Before evaluating a snippet, pass its text as `code` to `romacs_lint`.
From Lisp, try the same check directly.

```elisp
(require 'romacs-lint-snippet)
(romacs-lint-code "(buffer-read-only)\n(sleep-for 1)")
```

For whole modules pass `file` or a nonempty `files` array. Use absolute
paths or set `worktree` for relative paths. File access requires full
access. Supply dependency paths in an optional nonempty `context` array
to index those libraries without checking their bodies. For example,

```json
{"file":"lisp/org/org.el","context":["lisp/org/org-element.el","lisp/org/org-macs.el"]}
```

A pooled worker reads local UTF-8 files and looks for literal
top-level requires such as
`(require 'foo)`. It reads `foo.el` as data beside the caller or on the
local Lisp search path. This covers direct dependencies only. For dynamic
loads, differently named libraries and transitive dependencies, supply
`context`. An explicit context read error fails the request. Missing or
unreadable inferred dependencies leave the check partial. Inline `code`
never triggers this search.

Targets take precedence over explicit context, then inferred libraries.
The checker follows indexed structure includes and recognizes declarations
inside top-level `progn`, `eval-and-compile` and `eval-when-compile`.
It walks executable positions in buffer and conditional-binding forms.
The worker recognizes ordinary structure accessors and checks direct calls
inside defsubst, cl-defun, cl-defmethod and cl-defgeneric bodies. Argument
defaults, specializers and arbitrary macro bodies can escape inspection.
Generic methods can accept different arguments, so a generic declaration
alone imposes no arity. A bound variable can also have a function in a
separate library. File reviews flag this ambiguity as a warning.
A finding about a call gives the line of that call, any other the line of
its top-level form. From Lisp, `(romacs-lint-places PATH TEXT)` also gives
the positions of the function's name.
An undefined warning means the inputs and worker lack a known definition.
It never loads the targets or expands their macros. For definitions changed
since the worker image, run the Lisp check above in the defining VM.
Reader labels and named character escapes are unsupported: a form with
one is skipped, with a hint. A form that does not read is reported, and
checking goes on at the next line that starts with a paren. Trusted `tools/romacs-lint` loads
and expands code for deeper checking.

For a function you just evaluated, include `image` in a full-access request
to `romacs_lint`. You can also send `image` alone or with files.

```json
{"code":"(score xs)","image":["score","isolate-spawn"]}
```

The main VM captures just those names' call signatures when the request
arrives. The worker compares them with its own definitions and indexed
source, without running the function or loading its autoload. Each unique
name gets an `image` or `image-drift` hint with `source`, `live` and `worker`.
Values include exact counts, ranges such as `1..many`, `missing`, `autoload`,
`macro`, `special`, `unknown` and `unindexed` (no source declaration).
These summaries have no source line. Direct calls use indexed source
first, then a known live signature, then the lint worker's definition.
Before delivering the first page to each caller, the main VM rechecks
the requested signatures. If one changed, retry the request. A cursor
continues the frozen report. Equal arities say nothing about bodies.

For a stronger check within one VM, keep a function binding across an
operation and ask what changed. This example catches a replacement with
the same arity.

```elisp
(require 'romacs-call)
(let ((target (make-symbol "score")))
  (fset target (lambda (x) (1+ x)))
  (let ((check (romacs-call-watch target)))
    (fset target (lambda (x) (1- x)))
    (funcall check)))  ; :status expired, :reason binding
```

Compare `:before` and `:now`. Only `same-now` confirms the observed
fields still match. Changes undone between calls and edits inside a
keymap or closure can go undetected. Keep
the check only as long as needed, since it holds the original function.
For a dormant autoload, `(romacs-call-watch 'my-command t)` also
checks the source path selected by the VM and its byte digest without
loading the library. A missing path is nil. A read error, a file over
1 MiB or a chain longer than 16 cells yields `unknown`.

The lint worker runs with lint libraries. Its environment can differ from
both a cold worker and the session's last saved image. A `worker-definition`
hint means a named worker call depends on a definition that the draft
alone cannot deliver. Pass a self-contained quoted lambda or require the
defining library in the worker. Exercise the actual callback in a cold VM.

When a review or a failed check finds a recurring Lisp mistake, preserve
the failing example and a correct counterpart. Put the detection in a shared
lint rule when source provides enough evidence. Exercise both the agent
and trusted file paths. Keep a behavioral test at the owner for failures
that depend on execution, including callback order and buffer lifetime.

The `accessor-command` rule checks inherited accessors, constructors,
predicates and copiers against commands visible before loading and those
declared in indexed sources, including modes. Rename the slot, change
`:conc-name` or name the generated function explicitly. Dynamic definitions
can escape detection. Both tools check direct process buffer uses and
worker closures before expansion. Test worker code in a cold VM to verify
library availability and callback delivery.

For quick design feedback, `romacs_lint` checks multiline drafts and files
with the same [counter](../etc/romacs_lisp_style.py) as `smells.py`.
`long-function` flags more than 40 code lines, excluding comments, blanks,
docstrings and literal data. Extract one job into a named helper.
`long-file` flags more than 800 lines. Split by responsibility. Document
deliberate exceptions with `;; SMELL(long-function): reason` directly above
the definition or `;; SMELL(long-file): reason` in a file comment.

These hints apply to snapshots, including extensions and inherited libraries.
Only the repository check, `tools/check-derived`, compares owned Lisp with the
merge base and accounts for moves and existing debt. A `style-incomplete`
finding means the size check could not finish. For size checks alone, run
`python3 tools/romacs-lint --style-only FILE.el ...` without loading code or
starting Romacs. Exit 0 means within limits, 1 over, 2 incomplete.

Read each finding's rule, level, top-level line, symbol, message and
optional file. Repeated file warnings and hints share one record with
`lines` listing every occurrence, including the first. Errors stay separate.
For input larger than a request, use paths. For replies
larger than a frame, pass each `nextCursor` as `cursor` alone until absent.
Pages share the original result, expire after ten idle minutes and never
truncate a finding. Join successive `fragment` strings through
`moreFragment=false` and parse that JSON as one finding.

Keep ordinary Elisp idioms. An `unexpanded` hint marks a gap in coverage.
The draft checker follows `when` and `unless` guards without executing macros.
The `process-buffer` warning catches direct uses of a possibly detached
process buffer in `with-current-buffer`, `set-buffer`, `buffer-name` and
`kill-buffer`. The latter two default to the current buffer on nil.
Capture the buffer in the callback, then check it with `buffer-live-p`.
Keep independent cleanup outside that guard. This check recognizes simple
guards in the same function. It cannot track aliases or waits.
For slow interactive commands, lint the draft before trying it. A
`worker-closure` warning means the worker needs code and explicit inputs.
An `immediate-await` hint means the caller still waits. For example, with
lexical binding and a callback on the submitting VM:

```elisp
(let ((job (isolate-spawn '(lambda (xs) (apply #'+ xs)) xs)))
  (isolate-on-done job
    (lambda (done) (funcall callback (thaw (isolate-await done))))))
```

Test completion and error handling. Quoted worker code is data to the
draft checker. Recheck the live buffer and its modification tick before
applying results. For an external program use a process sentinel.

Keep advice with the library that knows the better operation. Set the
symbol's `romacs-lint-hint` property there, name the alternative and
explain when it applies. Exercise a draft and its correction in ERT.
See [the session lookups](agents/romacs-agent-core.el) and
[the draft tests](../test/romacs/lisp/romacs-lint-snippet-tests.el).
Treat worker suggestions as experiments. Measure the whole round trip
and recheck live state before applying a result.
