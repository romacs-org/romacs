#!/usr/bin/env python3
"""The render thread at rest, in a native --loadup session in a private
headless labwc: what it draws, and why, while nothing on screen changes.

The session runs under ROMACS_DIAGNOSTICS=1, so its render thread writes
its frame counters as `frame-stats' lines (frame_stats.rs): frames planned
and presented per demand reason, redraw requests and events and the scenes
the evaluator sent, a line a second while they move and none once they
rest.  Real keys (wtype) run the init's commands, which put the session in
each state; a state's frames are the last line after it less the last
before.

  idle       *scratch*, `blink-cursor-mode' off, nothing running: no frame
             is presented and the main thread uses under 1% of a core.
  blink      GNU's default blink after a command: the blink's own frames
             (two a second while it blinks) and no others.  It blinks ten
             times, about ten seconds, which bounds how long a state is held.
  chat       an agent chat beside *scratch*, its turn running: the live
             rule's clock, one frame a second, and, on a real GPU, the
             frames of the light that sweeps the rule, at most 33 a second.
  chat-poll  the same with a timer 20 times a second that changes nothing
             (the rate of the MCP endpoint's deferred poll): still the
             same frames alone.

Every frame presented answers a scene the evaluator sent (`scene_commits')
and names `redisplay' alone as its reason, except in the chat's two states
on a real GPU: there the rule's light moves, and a frame may name `motion'
(the window's motion clock, motion_clock.rs) instead or beside it.  Any
other frame the render thread asked for itself (an effect left standing, a
platform redraw) fails the state it shows up in, and so does `motion' in
the idle and blink states, or in any on a software renderer, which draws no
text animation.

The chat is a session made in place, with no harness behind it: its state
is `running', which is all the live rule and its timer read.

A state that should draw must also be seen to: the blink, the chat's clock
and its light have a least number of frames, counted against the time the
state was held, so a session that stopped drawing does not pass as one at
rest.

ROMACS_HARNESS_WLR_ENV (KEY=VALUE ...) is added to the session's
environment, to run the private compositor on a real GPU, where what the
software renderer suppresses moves: a run without it says nothing of
motion.  Every process gets a private HOME/XDG tree and the compositor's
WAYLAND_DISPLAY; DISPLAY is never set.  labwc, wlr-randr and wtype come
from --tools or PATH.

usage: rest_live.py --binary PATH --output DIR [--seconds 3..6] [--tools DIR]
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import time

import scene_helpers as scenes
import timers_live as tl

# The session starts in its work directory, where its records go.
INIT = ''';; -*- lexical-binding: t -*-
(setq inhibit-startup-screen t initial-scratch-message nil auto-save-timeout nil)
(blink-cursor-mode -1)
(defvar rest-live-work command-line-default-directory)
(defun rest-live-record (form)
  (write-region (concat (prin1-to-string form) "\\n") nil (expand-file-name "rest-state.el" rest-live-work)
                'append 'silent))
(defmacro rest-live-state (key name &rest body)
  `(global-set-key (kbd ,key) (lambda () (interactive) ,@body (rest-live-record '(,name)))))
(rest-live-state "<f5>" blink (blink-cursor-mode 1))
(rest-live-state "<f6>" chat
  (blink-cursor-mode -1)
  (require 'romacs-agent)
  (let ((session (romacs-agent--make :id "0a0a0a0a-0000-4000-8000-000000000001" :harness 'claude
                                     :provider "claude" :title "at rest" :state 'running
                                     :turn-start (float-time) :dir rest-live-work :cwd rest-live-work)))
    (puthash (romacs-agent-id session) session romacs-agent--sessions)
    (delete-other-windows)
    (romacs-agent-show session '(display-buffer-pop-up-window))
    (rest-live-record (cons 'shown (sort (mapcar (lambda (window) (buffer-name (window-buffer window)))
                                                 (window-list))
                                         #'string<)))))
(rest-live-state "<f7>" chat-poll (run-at-time 0.05 0.05 #'ignore))
(rest-live-record '(init))
'''

# Loop wakeups are left out: they ask for no line, so a line's count is
# only as new as the last frame work.  A loop that spins without drawing
# shows in the main thread's CPU.
COUNTS = ('redraw_requests', 'redraw_events', 'scene_commits', 'presents')
# Seconds a line may follow the frame work it reports (frame_stats.rs
# writes one a second), and then some for a loaded host.
SETTLE = 2.5
# The frames a second the motion clock keeps a loop to (motion_clock.rs,
# LOOP_RATE), and the least that shows one moving on a loaded host.
MOTION_RATE, LEAST_MOTION_RATE = 33, 5


def stats(text):
    """The `frame-stats' lines of TEXT, in order."""
    rows = []
    for line in text.splitlines():
        if line.startswith('{') and '"diagnostic":"frame-stats"' in line:
            try:
                rows.append(json.loads(line))
            except json.JSONDecodeError:
                pass
    return rows


def frames(first, last):
    """LAST's counters less FIRST's: the totals, the frames presented per
    reason, and the seconds between the two lines."""
    out = {name: last[name] - first[name] for name in COUNTS}
    reasons = {name: count - first['presented'].get(name, 0) for name, count in last['presented'].items()}
    out['presented'] = {name: count for name, count in reasons.items() if count}
    out['seconds'] = round((last['at_us'] - first['at_us']) / 1e6, 2)
    return out


def scene_frames(state):
    """STATE's frames that drew a scene, whatever else they were for."""
    return state['presented'].get('redisplay', 0)


def main_thread_percent(pid, seconds):
    """Percent of one core PID's main thread used over SECONDS."""
    stat = Path(f'/proc/{pid}/task/{pid}/stat')
    ticks = lambda: sum(int(f) for f in stat.read_text().rsplit(')', 1)[1].split()[11:13])
    before, start = ticks(), time.monotonic()
    time.sleep(seconds)
    return round(100 * (ticks() - before) / os.sysconf('SC_CLK_TCK') / (time.monotonic() - start), 2)


def held(log, pid, seconds):
    """The session's frames over SECONDS of its present state, and the main
    thread's share of a core.  The counters' last line is at most a second
    behind them, so it is read SETTLE after each end of the window: the
    frames are those of at least SECONDS (`window_seconds') and of the time
    between the two lines (`seconds'), which is 0 when nothing was drawn."""
    time.sleep(SETTLE)
    first = stats(log.read_text(errors='replace'))[-1]
    percent = main_thread_percent(pid, seconds)
    time.sleep(SETTLE)
    return {**frames(first, stats(log.read_text(errors='replace'))[-1]), 'window_seconds': seconds,
            'main_thread_percent': percent}


def measured(binary, args, output, report):
    def check(name, ok, detail):
        report['checks'].append({'check': name, 'ok': bool(ok), 'detail': detail})
        if not ok:
            report['failures'].append(name)

    def wanted_only(name, state, moving=False):
        """Each frame answers a scene the evaluator sent or, in a state
        whose text is MOVING, the motion clock.  The reason alone does not
        say so: a frame the render pass asked to follow (an effect it is
        still drawing) is named `redisplay' too, beside its effect.  The
        totals are compared, so two scenes drawn as one frame would hide
        one frame nobody sent: the bounds on each state's rate hold that,
        and idle is exact."""
        wanted = {'redisplay', 'motion'} if moving else {'redisplay'}
        check(f'{name}: no frame names a reason but {" and ".join(sorted(wanted))}',
              state['presented'].keys() <= wanted, state['presented'])
        motion = state['presented'].get('motion', 0) if moving else 0
        sent = max(scene_frames(state), state['presents'] - motion)
        check(f'{name}: no frame but those the evaluator sent{" and motion" if moving else ""}',
              sent <= state['scene_commits'] + 1, state)
        if moving:
            check(f'{name}: its light moves', motion >= LEAST_MOTION_RATE * state['window_seconds'], state)
            check(f'{name}: its light keeps to the motion clock', motion <= MOTION_RATE * state['seconds'] + 2, state)

    # The compositor's own renderer on a real GPU, when asked.
    gpu = dict(pair.split('=', 1) for pair in os.environ.get('ROMACS_HARNESS_WLR_ENV', '').split())
    with tl.session(binary, args, output, 'rest', report, False, init=INIT, extra_env=gpu) as (env, state, process, log):
        records = state.with_name('rest-state.el')
        seconds = args.seconds

        def enter(key, name):
            tl.keys(env, '-k', key)
            scenes.wait(lambda: f'({name})' in tl.records(records), 30, f'state {name}', process)

        scenes.wait(lambda: '(init)' in tl.records(records), args.timeout, 'init', process)
        scenes.wait(lambda: stats(log.read_text(errors='replace')), args.timeout, 'the first frame-stats line', process)
        tl.quiet(process, 2, args.timeout)
        report['renderer'] = next((line for line in log.read_text(errors='replace').splitlines()
                                   if line.startswith('romacs: gpu ')), None)

        # A real GPU alone draws text animations; a session that does not name
        # its renderer is allowed none.
        gpu_drawn = report['renderer'] is not None and 'type=Cpu' not in report['renderer']

        idle = report['idle'] = held(log, process.pid, seconds)
        check('idle: no frame is presented', idle['presents'] == 0 and not idle['presented'], idle)
        check('idle: no redraw is asked for', idle['redraw_requests'] == 0 and idle['redraw_events'] == 0, idle)
        check('idle: the main thread uses under 1% of a core', idle['main_thread_percent'] < 1, idle)

        # The blink starts half a second into the idle period the key's
        # command ends with, turns the cursor off or on each half second,
        # and stops after ten blinks, about ten seconds: most of the longest
        # hold.  Half its frames, by the time held, say it blinks.
        enter('F5', 'blink')
        blink = report['blink'] = held(log, process.pid, seconds)
        wanted_only('blink', blink)
        check('blink: it blinks', blink['presents'] >= seconds, blink)
        check('blink: two frames a second and no more', blink['presents'] <= 2 * blink['seconds'] + 2, blink)

        enter('F6', 'chat')
        check('chat: the chat shows beside *scratch*',
              '(shown "*agent: at rest*" "*scratch*")' in tl.records(records), tl.records(records))
        tl.quiet(process, .5, args.timeout)
        chat = report['chat'] = held(log, process.pid, seconds)
        wanted_only('chat', chat, gpu_drawn)
        check('chat: its clock ticks', scene_frames(chat) >= seconds - 2, chat)
        check('chat: one scene a second and no more', scene_frames(chat) <= chat['seconds'] + 2, chat)

        enter('F7', 'chat-poll')
        poll = report['chat_poll'] = held(log, process.pid, seconds)
        wanted_only('chat-poll', poll, gpu_drawn)
        check('chat-poll: the clock still ticks', scene_frames(poll) >= seconds - 2, poll)
        check('chat-poll: a timer that changes nothing presents nothing', scene_frames(poll) <= poll['seconds'] + 2, poll)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--binary', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--seconds', type=float, default=6,
                        help='how long each state is held: 3 (a CPU tick is then a third of a percent) to 6 '
                             '(the blink stops after ten seconds)')
    parser.add_argument('--timeout', type=float, default=240)
    parser.add_argument('--tools', help='directory with labwc, wlr-randr and wtype')
    args = parser.parse_args()
    if not 3 <= args.seconds <= 6:
        parser.error('--seconds takes 3 to 6')
    binary, output = args.binary.resolve(), args.output.resolve()
    output.mkdir(parents=True)
    report = {'binary': str(binary), 'binary_sha256': hashlib.sha256(binary.read_bytes()).hexdigest(),
              'checks': [], 'failures': []}
    try:
        measured(binary, args, output, report)
    except (AssertionError, RuntimeError, OSError, IndexError) as error:
        report['error'] = repr(error)
    report['status'] = 'PASS' if report['checks'] and not report['failures'] and 'error' not in report else 'FAIL'
    (output / 'report.json').write_text(json.dumps(report, indent=1) + '\n')
    print(report['status'], json.dumps({key: report.get(key) for key in
                                        ('idle', 'blink', 'chat', 'chat_poll', 'failures', 'error')}))
    return 0 if report['status'] == 'PASS' else 1


if __name__ == '__main__':
    raise SystemExit(main())
