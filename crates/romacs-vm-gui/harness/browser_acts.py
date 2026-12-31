"""Run against the start JSON of a disposable tools/romacs-headless with CEF."""
import json
import re
import struct
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from threading import Event, Thread

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / 'tools/lib'))
from headless import send_wtype, wtype_groups
from headless_mcp import UnixMcpClient


def start(peer, name, **args):
    peer.next_id += 1
    if name != 'romacs_identity':
        args['instance'] = peer.identity()
    peer._write(dict(jsonrpc='2.0', id=peer.next_id, method='tools/call',
                     params=dict(name=name, arguments=args)))
    return time.monotonic()


def finish(peer, began, error=False):
    peer.sock.settimeout(16)
    reply = json.loads(peer.stream.readline())
    assert reply['id'] == peer.next_id, reply
    result = reply['result']
    assert bool(result.get('isError')) == error, result
    return elapsed(began), result['content'][0]['text']


def elapsed(began):
    return round((time.monotonic() - began) * 1000, 1)


class Page(BaseHTTPRequestHandler):
    filling = Event()
    delayed = Event()
    release = Event()

    def do_GET(self):
        if self.path == '/filling':
            self.filling.set()
        if self.path == '/wait':
            self.delayed.set()
            self.release.wait(5)
        self.send_response(200)
        self.send_header('Content-Type', 'text/html')
        self.end_headers()
        if self.path == '/mail':
            self.wfile.write(b'''<title>Mail</title>
            <a style="display:block;position:fixed;inset:0" href="mailto:test@example.invalid">Mail</a>''')
            return
        self.wfile.write(b'''<title>Start</title>
            <button onclick="document.body.ariaBusy='true';fetch('/wait').then(()=>{
            document.title='delayed '+confirm('delayed?'); document.body.ariaBusy='false'})">Delay</button>
            <button onclick="document.title='asked '+confirm('immediate?')">Ask</button>
            <button onclick="document.title='changed'">Change</button>
            <input type=checkbox aria-label="Slow" oninput="fetch('/filling');let end=Date.now()+1400;while(Date.now()<end){}">
''')

    def log_message(self, *_):
        pass


def ref(page, label):
    return int(next(line.split()[0] for line in page['elements'].splitlines() if label in line))


def click(page, label, **options):
    return dict(page=page['page'], action='click', ref=ref(page, label), **options)


def line(a, b, control, p, q):
    Page.delayed.clear()
    Page.release.clear()
    first = start(a, 'browser_act', **click(p, 'Delay', dialog='dismiss'))
    assert Page.delayed.wait(4)
    second = start(b, 'browser_act', **click(p, 'Change', dialog='accept'))
    other = start(control, 'browser_act', **click(q, 'Change'))
    ms, response = finish(control, other)
    assert ms < 1500 and json.loads(response)['title'] == 'changed', (ms, response)
    Page.release.set()
    _, answer = finish(a, first)
    resume, follow = finish(b, time.monotonic())
    print('independent and handoff (ms)', ms, resume, answer, follow, flush=True)
    assert 'dismissed' in json.loads(answer)['dialogs']
    assert json.loads(follow)['title'] == 'changed' and 'dialogs' not in json.loads(follow)
    assert resume < 1500


def withdraw(meta, a, control, p, lost, performing):
    """Withdraw a queued act, or interrupt its fill after it was promoted."""
    Page.delayed.clear()
    Page.release.clear()
    Page.filling.clear()
    first = start(a, 'browser_act', **click(p, 'Delay'))
    assert Page.delayed.wait(4)
    page = p['page']
    with UnixMcpClient(meta['socket']) as peer:
        peer.schemas()
        start(peer, 'browser_act', **click(p, 'Change', fill=[[ref(p, 'Slow'), True]]))

        def watches(count):
            deadline = time.monotonic() + 3
            query = f"(cl-count {page} romacs-agent-browser--watches :key #'car)"
            while control.call('romacs_eval', dict(code=query)) != str(count):
                assert time.monotonic() < deadline, count
                time.sleep(0.03)

        watches(2)
        assert not Page.filling.is_set()
        if performing:
            Page.release.set()
            finish(a, first)
            assert Page.filling.wait(4)
        if lost:
            peer.close()
        else:
            peer._write(dict(jsonrpc='2.0', method='notifications/cancelled', params=dict(requestId=peer.next_id)))
        if not performing:
            watches(1)
            Page.release.set()
            finish(a, first)
        watches(0)
        assert Page.filling.is_set() == performing
        title = control.call('browser_eval', dict(page=page, expression='document.title'))['value']
        assert title == 'delayed false', title
        print('lost' if lost else 'cancel', 'performing' if performing else 'queued', title, flush=True)


def question(a, p, keys, lisp):
    a.call('browser_show', dict(page=p['page']))
    ask = a.call('browser_act', click(p, 'Ask'))
    blocked = a.call('browser_act', click(p, 'Change'))
    press = a.call('browser_act', dict(page=p['page'], action='press', text='a'))
    print('question', ask, blocked, press, flush=True)
    keys('n')
    until = time.monotonic() + 4
    while lisp('romacs-browser-dialogs--asking') != 'nil':
        assert time.monotonic() < until
        time.sleep(0.05)
    assert 'Not done: press' in press['note']
    assert 'Not done' not in ask.get('note', '')
    assert blocked['title'] != 'changed'
    assert a.call('browser_eval', dict(page=p['page'], expression='document.title'))['value'] == 'asked false'
    assert a.call('browser_act', click(p, 'Change'))['title'] == 'changed'
    assert 'Not done: click. The page waits for an answer to its question' in blocked['note']


def mail(a, q, url, lisp, runtime, size):
    from server_live import VirtualPointer

    page = q['page']
    a.call('browser_show', dict(page=page))
    shown = a.call('browser_navigate', dict(page=page, url=url+'mail', include='elements'))
    lisp(f"""(progn (require 'browse-url) (defvar browser-test-mail 0)
          (setq browser-test-mail 0 browse-url-mailto-function
             (lambda (&rest _) (setq browser-test-mail (1+ browser-test-mail))))
          (select-window (get-buffer-window (romacs-browser-page-buffer {page}))) t)""")
    response = a.call('browser_act', click(shown, 'Mail'))
    count = int(lisp('browser-test-mail'))
    print('mail', response, count, flush=True)
    assert 'mailto:test@example.invalid' in response['mailto'] and count == 0

    def composed(expected):
        until = time.monotonic() + 4
        while int(lisp('browser-test-mail')) != expected:
            assert time.monotonic() < until, (expected, lisp('browser-test-mail'))
            time.sleep(0.05)

    def send(key):
        sent = a.call('romacs_send_keys', dict(keys=key))
        assert not sent['timedOut'] and not sent['undelivered'], sent

    send('f')
    until = time.monotonic() + 4
    while lisp('this-command') != 'romacs-browser-follow-hint':
        assert time.monotonic() < until
        time.sleep(0.05)
    send('a')
    composed(1)
    a.call('browser_eval', dict(page=page, expression="document.querySelector('a').focus();1"))
    send('RET')
    composed(2)
    pointer = VirtualPointer(dict(XDG_RUNTIME_DIR=runtime, WAYLAND_DISPLAY='wayland-0'))
    try:
        x, y, right, bottom = map(int, re.findall(r'\d+', lisp('(window-inside-pixel-edges)')))
        pointer.move((x+right)//2, (y+bottom)//2, tuple(map(int, size.split('x'))))
        time.sleep(0.15)
        for down in (1, 0):
            pointer.send(5, 2, struct.pack('<III', int(time.time() * 1000) & 0xffffffff, 272, down))
            pointer.send(5, 4)
            time.sleep(0.1)
    finally:
        pointer.sock.close()
    composed(3)
    print('hint, RET, mouse composed once each', flush=True)


def main():
    meta = json.loads(Path(sys.argv[1]).read_text())
    runtime = Path(meta['runtimeDir'])
    assert not meta['initErrors'] and runtime.name == 'rh-' + meta['id']
    assert Path(meta['socket']) == runtime / 'romacs/h/server.sock'
    with ThreadingHTTPServer(('127.0.0.1', 0), Page) as server:
        Thread(target=server.serve_forever, daemon=True).start()
        url = f'http://127.0.0.1:{server.server_port}/'
        with UnixMcpClient(meta['socket']) as a, UnixMcpClient(meta['socket']) as b, UnixMcpClient(meta['socket']) as c:
            for peer in (a, b, c):
                peer.schemas()
                assert peer.identity() == meta['instance']
            def lisp(code):
                return c.call('romacs_eval', dict(code=code))

            def keys(names):
                send_wtype(Path(meta['toolsDir']), runtime, wtype_groups(names))

            p, q = [a.call('browser_open', dict(url=url, include='elements')) for _ in range(2)]
            try:
                line(a, b, c, p, q)
                for performing in (False, True):
                    for lost in (False, True):
                        withdraw(meta, a, c, p, lost, performing)
                        if performing:
                            a.call('browser_eval', dict(page=p['page'], expression="document.querySelector('input').checked=false"))
                question(a, p, keys, lisp)
                mail(a, q, url, lisp, runtime, meta['size'])
            finally:
                Page.release.set()
                c.call('browser_close', dict(pages=[p['page'], q['page']]))
        server.shutdown()


if __name__ == '__main__':
    main()
