#!/usr/bin/env python3
"""Where a start and a restart spend their time, under a real init.

A private session (parity_live.py: its own headless labwc, HOME, XDG,
TMPDIR and runtime directory) loads a copy of a real init (--init, read
only; its symlink followed) with the small files it reads beside it
(--config-file) and the source trees it loads by path (--tree NAME=DIR,
copied to ~/NAME).  Live data (databases, chat archives, mail) is never
copied: an init that wants it meets an empty directory.  Before the init,
a hook records each file loaded and when.

The session visits files of several kinds (Org, Elisp, C,
Markdown, Python, a directory), shows two of them, then runs
M-x romacs-restart.  Each process's CPU time, run delay, major faults and
bytes read (/proc) are read at its milestones, and the restore's own
report times each step (warm-restart.el :steps).  The report is one
clock from the restart key: when the old process exits, when the new one
paints, loads its init and restores each buffer.

first_usable is when a private F12 command runs in the focused, restored
selection.  It includes discovery (the 25 ms probe timer) and input
delivery, and does not measure pixel presentation.  A restart ignores a
key pressed before its windows are on screen (prompt/discard.rs), so F12
is pressed again until it runs.  restored is when
warm-restart-last-report is set, even if that happens first.  Instruction
counts cover the successor's evaluator from the end of init.  /proc
samples are taken when the harness observes each event, possibly later.
--hidden-bytes adds one undisplayed, unsaved ASCII buffer of that size.

--evict drops the binary, its stores and the Lisp from the page cache
before the first start, so it reads them from disk; --eval adds a form
before the init (an option to compare, say).  --notmuch adds a notmuch
draft (on notmuch_fixture.py's synthetic store) and --agent an agent
session (fake_harness.py, its log buffer) to what the restart restores.

usage: restart_profile.py --romacs BIN --output DIR --init FILE
                          [--config-file FILE]... [--tree NAME=DIR]...
                          [--evict] [--eval FORM]... [--notmuch] [--agent]
                          [--hidden-bytes N]
"""
import argparse
import json
import os
from pathlib import Path
import shutil
import sys
import time

import agent_live
import notmuch_fixture
import parity_live
from parity_live import K, M, T, Engine, lisp_string, plist, prepare_world, private_tree, wait
from restart_live import Pid, ready

ROOT = Path(__file__).resolve().parents[3]

PRELUDE = r''';; -*- lexical-binding: t -*-
(defvar rp-loads nil)
(defvar rp-init-start (float-time))
(add-hook 'after-load-functions (lambda (file) (push (cons file (float-time)) rp-loads)))
'''

POSTLUDE = '''
;; The private session's agents: this machine's own harness, no other
;; machine reached (an init's machines would be dialled over ssh).
(with-eval-after-load 'romacs-agent
  (setq romacs-agent-machines nil
        romacs-agent-providers '(("claude" . "~/.claude"))
        romacs-agent-default-provider "claude"))
(defvar rp-init-end (float-time))
(defvar rp-base (and (fboundp 'romacs-instructions) (romacs-instructions)))
(defvar rp-key nil)
(defvar rp-done nil)
(defun rp-stamp ()
  (list (float-time) (when-let* ((base rp-base) (now (romacs-instructions))) (- now base))))
(defun rp-window ()
  (when (and (eq (frame-focus-state) t) (not (window-minibuffer-p)))
    (with-current-buffer (window-buffer)
      (list (buffer-name) buffer-file-name (symbol-name major-mode)
            (window-point) (char-after (window-point))))))
(global-set-key [f12] (lambda () (interactive)
                       (setq rp-key (list (rp-window) (rp-stamp)))))
(add-variable-watcher 'warm-restart-last-report
  (lambda (_ value op _where)
    (when (and (eq op 'set) value (not rp-done))
      (setq rp-done (rp-stamp)))))
(load {probe} nil t)
(with-temp-file (expand-file-name "pid" parity-probe-dir) (insert (number-to-string (emacs-pid))))
(with-temp-file (expand-file-name "alive" parity-probe-dir) (insert (number-to-string (float-time))))
'''

SAMPLES = [  # (a library for kind el, else a source relative to the repository; kind)
    ('doc/agent-protocol.org', 'org'), ('doc/gnosis.org', 'org'),
    ('warm-restart', 'el'), ('simple', 'el'), ('window', 'el'),
    ('romacs-gui-loadup', 'el'), ('files', 'el'),
    ('crates/vendor/tree-sitter/src/parser.c', 'c'), ('crates/vendor/tree-sitter/src/subtree.c', 'c'),
    ('crates/vendor/tree-sitter/src/node.c', 'c'),
    ('AGENTS.md', 'md'), ('ledger/divergences/README.md', 'md'), ('crates/romacs-vm-gui/harness/README.md', 'md'),
    ('crates/romacs-vm-gui/harness/parity_live.py', 'py'), ('crates/romacs-vm-gui/harness/restart_live.py', 'py'),
    ('tools/test-ert', 'py'),
    ('Cargo.toml', 'toml'), ('README.md', 'md'), ('subr', 'el'), ('startup', 'el'),
]


def proc(pid):
    """The main thread's CPU and run delay in seconds, and the process's
    major faults, CPU over all threads and bytes read from storage."""
    try:
        stat = Path(f'/proc/{pid}/stat').read_text().rsplit(')', 1)[1].split()
        sched = Path(f'/proc/{pid}/schedstat').read_text().split()
        io = dict(line.split(': ') for line in Path(f'/proc/{pid}/io').read_text().splitlines())
    except (FileNotFoundError, ProcessLookupError):
        return None
    tick = os.sysconf('SC_CLK_TCK')
    # Fields after the name, 0-based from state: majflt 9, utime 11, stime 12.
    return {'cpu': int(sched[0]) / 1e9, 'run_delay': int(sched[1]) / 1e9, 'majflt': int(stat[9]),
            'utime': int(stat[11]) / tick, 'stime': int(stat[12]) / tick, 'read_bytes': int(io['read_bytes'])}


def evict(paths):
    """Advise the kernel to drop PATHS' files from the page cache (no root
    needed): the next reads go to disk, as under memory pressure.  Returns
    the size of the files advised."""
    total = 0
    for top in paths:
        for directory, _, names in os.walk(top):
            for name in names:
                try:
                    fd = os.open(os.path.join(directory, name), os.O_RDONLY)
                except OSError:
                    continue
                try:
                    os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_DONTNEED)
                    total += os.fstat(fd).st_size
                finally:
                    os.close(fd)
    return total


def place(home, args):
    config = home / '.config/romacs'
    config.mkdir(parents=True, exist_ok=True)
    for name in args.config_file:
        source = Path(name).expanduser()
        if source.is_dir():
            shutil.copytree(source, config / source.name, symlinks=False)
        elif source.exists():
            shutil.copy(source, config / source.name)
    for pair in args.tree:
        name, directory = pair.split('=', 1)
        shutil.copytree(Path(directory).expanduser(), home / name, ignore=shutil.ignore_patterns('.git'))
    init = Path(args.init).expanduser().resolve().read_text()
    (config / 'init.el').write_text(PRELUDE + ''.join(f'{form}\n' for form in args.eval) + init + POSTLUDE.format(probe=lisp_string(str(parity_live.PROBE))))


def files(work):
    out = []
    for i, (relative, kind) in enumerate(SAMPLES):
        source = parity_live.lisp_layout.library(ROOT, relative) if kind == 'el' else ROOT / relative
        target = work / f'{i:02d}-{source.name}'
        shutil.copy(source, target)
        out.append(target)
    return out


def hidden_text(engine: Engine, size: int, *, create: bool = False) -> str:
    """Return the digest only for the expected hidden, unsaved buffer."""
    setup = f'(insert (make-string {size} ?x))' if create else ''
    lookup = 'generate-new-buffer' if create else 'get-buffer'
    digest = engine.ask(f'''(with-current-buffer ({lookup} "restart-profile.txt")
      {setup}
      (and (equal (buffer-name) "restart-profile.txt")
           (not (get-buffer-window (current-buffer) t))
           (not buffer-file-name) (buffer-modified-p)
           (= (buffer-size) {size}) (buffer-hash)))''')
    if not digest:
        raise RuntimeError(f'expected {size} bytes of hidden unsaved text')
    return digest


# Seconds between two F12s: past the pause that ends what a restart ignores.
RESEND = .35


def measure_restore(engine: Engine, window: list, pressed: float) -> dict:
    """Watch both milestones together. A fast restore can beat the key."""
    result = {}

    def observe():
        selected, key, done, error = engine.ask(
            "(list (rp-window) rp-key rp-done (plist-get (bound-and-true-p warm-restart-last-report) :error))")
        if error:
            raise RuntimeError(f'restore failed: {error}')
        if key and (key[0] != window or 'key_sent' not in result):
            raise RuntimeError(f'key handled in {key[0]}, expected {window}')
        for name, stamp in [('first_usable', key and key[1]), ('restored', done)]:
            if stamp and name not in result:
                result[name] = stamp[0] - pressed
                result[name + '_instructions'] = stamp[1]
                result['new_proc_' + name] = proc(engine.process.pid)
        now = time.time() - pressed
        if selected == window and not key and now - result.get('key_sent', -RESEND) >= RESEND:
            result['key_sent'] = now
            engine.keys(K('F12'))
        return key and done

    wait(observe, engine.timeout, f'F12 in {window} and restore report', engine.process, .005)
    return result


def snapshot(engine, pid):
    """The session's own clock and records."""
    data = engine.ask('''(list :now (float-time) :init-start rp-init-start :init-end (and (boundp 'rp-init-end) rp-init-end)
 :loads (mapcar (lambda (l) (list (file-name-nondirectory (car l)) (cdr l))) (reverse rp-loads))
 :buffers (mapcar (lambda (b) (list (buffer-name b) (symbol-name (buffer-local-value 'major-mode b)))) (buffer-list))
 :report (and (bound-and-true-p warm-restart-last-report)
              (list :seconds (plist-get warm-restart-last-report :seconds)
                    :complete (not (warm-restart--keep-p warm-restart-last-report))
                    :buffers (plist-get warm-restart-last-report :buffers)
                    :records (plist-get warm-restart-last-report :records)
                    :skipped (plist-get warm-restart-last-report :skipped)
                    :problems (length (plist-get warm-restart-last-report :problems))
                    :steps (mapcar (lambda (step) (mapcar (lambda (x) (if (symbolp x) (symbol-name x) x)) step))
                                   (plist-get warm-restart-last-report :steps)))))''', timeout=120)
    return {'lisp': plist(data) if isinstance(data, list) else data, 'proc': proc(pid),
            'exe': os.readlink(f'/proc/{pid}/exe')}


def launch_profile(home):
    path = home / '.local/state/romacs/launch-profile.json'
    return json.loads(path.read_text()) if path.exists() else None


def checked_restore(data: list) -> dict:
    restore = plist(data)
    if not restore.get('buffers') or restore['buffers'] + restore['skipped'] != restore.get('records'):
        raise RuntimeError('restore report did not account for all records')
    if not restore.get('complete'):
        raise RuntimeError('incomplete restore: carried text may be missing')
    return restore


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument('--romacs', required=True)
    parser.add_argument('--output', required=True, type=Path)
    parser.add_argument('--init', required=True)
    parser.add_argument('--config-file', action='append', default=[])
    parser.add_argument('--tree', action='append', default=[])
    parser.add_argument('--tools', default=parity_live.TOOLS)
    parser.add_argument('--timeout', type=float, default=180)
    parser.add_argument('--evict', action='store_true',
                        help='drop the binary, its stores, the Lisp and the private tree from the page cache before the first start')
    parser.add_argument('--eval', action='append', default=[], help='a form to evaluate before the init')
    parser.add_argument('--notmuch', action='store_true', help='restore a notmuch draft too')
    parser.add_argument('--agent', action='store_true', help='restore an agent session too')
    parser.add_argument('--hidden-bytes', type=int, default=0, help='bytes of unsaved text in an extra hidden buffer')
    args = parser.parse_args()
    if args.hidden_bytes < 0:
        parser.error('--hidden-bytes must be nonnegative')
    return args


def prepare_session(args: argparse.Namespace, root: Path, home: Path, env: dict) -> list[Path]:
    """Install the private init and optional fixtures before preparing the world."""
    env.update(ROMACS_GUI_FONT='Iosevka', ROMACS_GUI_FONT_SIZE='14')
    if os.environ.get('ROMACS_GNU_SOURCE'):
        env['ROMACS_GNU_SOURCE'] = os.environ['ROMACS_GNU_SOURCE']
    if args.notmuch:
        notmuch_fixture.build(root / 'notmuch', time.time())
        env.update(notmuch_fixture.environment(root / 'notmuch'))
    if args.agent:
        (home / '.claude').mkdir(parents=True, exist_ok=True)
        env['FAKE_HARNESS_LOG'] = str(root / 'harness-calls.jsonl')
        env[agent_live.MARK] = str(root.resolve())
        args.eval.append(f"(setq romacs-agent-claude-program {lisp_string(str(agent_live.HARNESS))})")
    place(home, args)
    return files(root / 'work')


def evict_runtime(binary: str, root: Path) -> int:
    runtime = Path(binary).resolve().parent
    root_file = runtime / 'romacs-runtime-root'
    trees = [runtime, root, '/usr/share/emacs/site-lisp']
    if root_file.exists():
        tree = Path(root_file.read_text().strip())
        trees += [tree / 'lisp', tree / 'etc']
    os.sync()  # dirty pages are not dropped
    return evict(trees)


def open_buffers(engine: Engine, visited: list[Path], args: argparse.Namespace) -> None:
    """Visit the sample files, split the frame, edit and open any draft and chat."""
    root = engine.root
    forms = ' '.join(f'(find-file-noselect {lisp_string(str(p))})' for p in visited)
    engine.ask(f'(progn {forms} (dired-noselect {lisp_string(str(root / "work"))}) '
               f'(switch-to-buffer (get-file-buffer {lisp_string(str(visited[0]))})) '
               f'(split-window-right) (other-window 1) '
               f'(switch-to-buffer (get-file-buffer {lisp_string(str(visited[2]))})) '
               f'(with-current-buffer (get-file-buffer {lisp_string(str(visited[3]))}) (goto-char 2000) (insert ";; edit\\n")) t)',
               timeout=300)
    if args.notmuch:
        engine.ask('(progn (require (quote notmuch)) (let ((notmuch-always-prompt-for-sender nil)) (notmuch-mua-new-mail)) '
                   '(message-goto-body) (insert "A draft.\\n") t)', timeout=120)
    if args.agent:
        sid = engine.ask(f'(progn (require (quote romacs-agent)) (romacs-agent-id (romacs-agent-start {lisp_string(str(root / "work"))} "say hello" nil "claude")))',
                         timeout=120)
        wait(lambda: engine.ask(f'(format "%s" (romacs-agent-state (romacs-agent-get {lisp_string(sid)})))') == 'idle', 120, 'the agent session idle')
        # Its chat, as opening it from the board makes it: what a restart carries.
        engine.ask(f'(progn (require (quote romacs-agent-log)) (buffer-name (romacs-agent-log-chat (romacs-agent-get {lisp_string(sid)}))))')


def before_restart(engine: Engine, pid: int) -> dict:
    ready(engine, 't', 'buffers settled')
    window = engine.ask('(rp-window)')
    if not window:
        raise RuntimeError('no focused window before restart')
    return {'buffers': engine.ask('(length (buffer-list))'), 'proc': proc(pid),
            'window': window, 'loadavg': os.getloadavg()}


def restart(engine: Engine, pid: int, before: dict, home: Path) -> dict:
    """Drive M-x romacs-restart and time the old process and its successor."""
    (engine.probe_dir / 'alive').unlink()
    (engine.probe_dir / 'pid').unlink()
    engine.keys(M('x'))
    ready(engine, '(minibufferp)', 'M-x prompt')
    engine.keys(T('romacs-restart'))
    ready(engine, '(and (minibufferp) (equal (minibuffer-contents-no-properties) "romacs-restart"))', 'typed')
    pressed = time.time()
    engine.keys(K('Return'))
    old_last = proc(pid)
    while engine.process.poll() is None and time.time() - pressed < engine.timeout:
        sample = proc(pid)
        if sample:
            old_last = sample
        time.sleep(.02)
    old_gone = time.time() - pressed
    wait(lambda: (engine.probe_dir / 'pid').exists(), engine.timeout * 2, 'the new process')
    wait(lambda: (engine.probe_dir / 'alive').exists(), engine.timeout * 2, 'the new process init')
    alive = time.time() - pressed
    new_pid = int((engine.probe_dir / 'pid').read_text())
    engine.process = Pid(new_pid)
    engine.processes.append(engine.process)
    at_alive = proc(new_pid)
    milestones = measure_restore(engine, before['window'], pressed)
    return {'pressed': pressed, 'old_gone': old_gone, 'old_proc_last': old_last, 'old_before': before['proc'],
            'new_alive': alive, 'new_proc_alive': at_alive, **milestones,
            'launch': launch_profile(home), **snapshot(engine, new_pid)}


def profile(args: argparse.Namespace) -> dict:
    base = Path(os.environ.get('TMPDIR', '/tmp'))
    root, home, env = private_tree('romacs', base, args.tools, prefix='restart-profile-')
    report = {'romacs': args.romacs, 'root': str(root), 'hidden_bytes': args.hidden_bytes}
    visited = prepare_session(args, root, home, env)
    report['world_seconds'] = prepare_world(args.romacs, env, root / 'work')
    if args.evict:
        report['evicted_bytes'] = evict_runtime(args.romacs, root)
    started = time.time()
    engine = Engine('romacs', [args.romacs, '--loadup'], root, None, env, args.timeout).start(args.tools)
    try:
        wait(lambda: (engine.probe_dir / 'alive').exists(), args.timeout, 'the first init')
        first_alive = time.time()
        ready(engine, '(eq (frame-focus-state) t)', 'focus')
        pid = int((engine.probe_dir / 'pid').read_text())
        report['start'] = {'wall_to_alive': first_alive - started, 'launch': launch_profile(home), **snapshot(engine, pid)}
        open_buffers(engine, visited, args)
        if args.hidden_bytes:
            report['hidden_hash'] = hidden_text(engine, args.hidden_bytes, create=True)
        report['before_restart'] = before_restart(engine, pid)
        report['restart'] = restart(engine, pid, report['before_restart'], home)
        if args.hidden_bytes and hidden_text(engine, args.hidden_bytes) != report['hidden_hash']:
            raise RuntimeError('hidden unsaved text changed across restart')
    finally:
        engine.stop()
        if args.agent:
            agent_live.end_marked(str(root.resolve()))
    return report


def print_summary(report: dict, restore: dict) -> None:
    r = report['restart']
    print(json.dumps({'first_start_wall': round(report['start']['wall_to_alive'], 2), 'old_gone': round(r['old_gone'], 2),
                      'new_alive': round(r['new_alive'], 2), 'first_usable': round(r['first_usable'], 3),
                      'restored': round(r['restored'], 3), 'hidden_bytes': report['hidden_bytes'],
                      'restore_seconds': restore.get('seconds'), 'buffers': restore.get('buffers'),
                      'skipped': restore.get('skipped'), 'problems': restore.get('problems')}, default=str))
    for step in restore.get('steps') or []:
        step = plist(step)
        what = f"part {step.get('part')}" if 'part' in step else f"{step.get('name')} ({step.get('mode')})"
        print(f"  waited {step.get('wait', 0):7.3f}  took {step.get('seconds', 0):7.3f}  {what}")


def main() -> int:
    args = parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    report = profile(args)
    restore = checked_restore(report['restart']['lisp']['report'])
    (args.output / 'report.json').write_text(json.dumps(report, indent=1, default=str))
    print_summary(report, restore)
    return 0


if __name__ == '__main__':
    sys.exit(main())
