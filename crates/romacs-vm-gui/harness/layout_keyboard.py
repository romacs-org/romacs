"""A physical keyboard for a live harness: evdev keys with a real xkb keymap,
typed through the private compositor's zwp_virtual_keyboard_v1, and an X
server in that compositor for the binary's X11 half.

wtype types characters through a keymap of its own, so it cannot say what a
key of a second layout sends. Here the compositor and the editor resolve the
keys as they do a real keyboard's.
"""
import contextlib
import ctypes
import os
from pathlib import Path
import socket
import struct
import subprocess
import time

KEYS = {char: code for row, first in (('qwertyuiop[]', 16), ("asdfghjkl;'`", 30), ('\\zxcvbnm,./', 43), ('1234567890-=', 2))
        for code, char in enumerate(row, first)}
KEYS |= {'RET': 28, 'ESC': 1, 'CAPS': 58, 'SPC': 57, 'TAB': 15, 'DEL': 14} | {f'F{n}': 58 + n for n in range(1, 11)}
# A modifier's own key and its bit in the keymap.
MODIFIERS = {'C': (29, 4), 'M': (56, 8), 'S': (42, 1), 'AltGr': (100, 128)}
CAPS_LOCK = 2
# The client's objects; the compositor wants their numbers used in order.
REGISTRY, CALLBACK, SEAT, MANAGER, KEYBOARD = 2, 3, 4, 5, 6


def compile_keymap(layout):
    names, variants = zip(*(name.partition(':')[::2] for name in layout.split(',')))
    keymap = subprocess.run(['xkbcli', 'compile-keymap', '--layout', ','.join(names), '--variant', ','.join(variants)],
                            capture_output=True, text=True, check=True).stdout
    return keymap.encode() + b'\0'


def chord(text):
    """The modifiers' (KEY, BIT) and the key of TEXT, as `C-x'."""
    held = []
    while (modifier := text.partition('-')[0]) in MODIFIERS and len(text) > len(modifier) + 1:
        held.append(MODIFIERS[modifier])
        text = text[len(modifier) + 1:]
    return held, KEYS[text]


class Keyboard:
    """A keyboard on the compositor's socket PATH with LAYOUT, as `us,gr' or `gr,us:dvorak'."""

    def __init__(self, path, layout):
        self.socket = socket.socket(socket.AF_UNIX)
        self.socket.settimeout(30)
        self.socket.connect(str(path))
        self.group, self.locked, self.buffer = 0, 0, b''
        self.send(1, 1, struct.pack('=I', REGISTRY))
        names = self.roundtrip()
        for interface, version, new in (('wl_seat', 1, SEAT), ('zwp_virtual_keyboard_manager_v1', 1, MANAGER)):
            name = interface.encode() + b'\0'
            self.send(REGISTRY, 0, struct.pack('=II', names[interface], len(name)) + name + b'\0' * (-len(name) % 4)
                      + struct.pack('=II', version, new))
        self.send(MANAGER, 0, struct.pack('=II', SEAT, KEYBOARD))
        self.set_layout(layout)

    def send(self, target, opcode, body=b'', fd=None):
        ancillary = [] if fd is None else [(socket.SOL_SOCKET, socket.SCM_RIGHTS, struct.pack('i', fd))]
        self.socket.sendmsg([struct.pack('=IHH', target, opcode, 8 + len(body)) + body], ancillary)

    def roundtrip(self):
        """Wait until the compositor has done what was sent: the globals it named meanwhile."""
        self.send(1, 0, struct.pack('=I', CALLBACK))
        names = {}
        while True:
            while len(self.buffer) >= 8 and len(self.buffer) >= (size := struct.unpack('=IHH', self.buffer[:8])[2]):
                target, opcode, _ = struct.unpack('=IHH', self.buffer[:8])
                body, self.buffer = self.buffer[8:size], self.buffer[size:]
                if (target, opcode) == (1, 0):
                    raise RuntimeError(f'the compositor refused the keyboard: {body!r}')
                if (target, opcode) == (REGISTRY, 0):
                    name, length = struct.unpack('=II', body[:8])
                    names[body[8:7 + length].decode()] = name
                if target == CALLBACK:
                    return names
            self.buffer += self.socket.recv(65536)

    def set_layout(self, layout):
        keymap = compile_keymap(layout)
        fd = os.memfd_create('keymap')
        try:
            os.write(fd, keymap)
            self.send(KEYBOARD, 0, struct.pack('=II', 1, len(keymap)), fd)
        finally:
            os.close(fd)
        self.set_group(0)

    def set_group(self, group):
        self.group = group
        self.modifiers(0)
        self.roundtrip()

    def modifiers(self, bits):
        self.send(KEYBOARD, 2, struct.pack('=IIII', bits, 0, self.locked, self.group))

    def key(self, code, down):
        self.send(KEYBOARD, 1, struct.pack('=III', int(time.monotonic() * 1000) & 0xffffffff, code, down))

    def press(self, text):
        held, code = chord(text)
        bits = 0
        for key, bit in held:
            bits |= bit
            self.key(key, 1)
            self.modifiers(bits)
        self.key(code, 1)
        self.key(code, 0)
        for key, bit in reversed(held):
            bits &= ~bit
            self.key(key, 0)
            self.modifiers(bits)
        if text == 'CAPS':
            self.locked ^= CAPS_LOCK
            self.modifiers(0)
        self.roundtrip()


def x_server(session):
    """Give SESSION's binary an X display instead of the compositor's own: an
    X server that is one window of the compositor. Its display number is far
    from the desktop's and has neither a lock nor a socket."""
    number = next(n for n in range(80, 200)
                  if not any(os.path.lexists(path) for path in (f'/tmp/.X{n}-lock', f'/tmp/.X11-unix/X{n}')))
    log = (session.log.parent / 'xwayland.log').open('w')
    with log:
        session.processes.append(subprocess.Popen(['Xwayland', f':{number}', '-nolisten', 'tcp', '-geometry', '1200x780'],
                                                  env=dict(session.env, XDG_RUNTIME_DIR=str(session.root)),
                                                  stdout=log, stderr=log))
    del session.env['WAYLAND_DISPLAY']
    session.env.update(DISPLAY=f':{number}', WINIT_UNIX_BACKEND='x11')
    deadline = time.monotonic() + 30
    while not Path(f'/tmp/.X11-unix/X{number}').exists():
        if time.monotonic() > deadline:
            raise RuntimeError('the private X server did not start')
        time.sleep(.05)


class Attributes(ctypes.Structure):
    _fields_ = [('x', ctypes.c_int), ('y', ctypes.c_int), ('width', ctypes.c_int), ('height', ctypes.c_int),
                ('rest', ctypes.c_byte * 200)]


@contextlib.contextmanager
def x_display(name):
    x = ctypes.CDLL('libX11.so.6')
    x.XOpenDisplay.restype, x.XDefaultRootWindow.restype = ctypes.c_void_p, ctypes.c_ulong
    display = ctypes.c_void_p(x.XOpenDisplay(name.encode()))
    if not display:
        raise RuntimeError(f'no X display {name}')
    try:
        yield x, display
    finally:
        x.XCloseDisplay(display)


def focus_x_window(name):
    """Focus the largest window of X display NAME, which has no window manager to."""
    with x_display(name) as (x, display):
        root, parent, children, count = ctypes.c_ulong(), ctypes.c_ulong(), ctypes.POINTER(ctypes.c_ulong)(), ctypes.c_uint()
        x.XQueryTree(display, ctypes.c_ulong(x.XDefaultRootWindow(display)), ctypes.byref(root), ctypes.byref(parent),
                     ctypes.byref(children), ctypes.byref(count))
        sizes = {}
        for window in children[:count.value]:
            attributes = Attributes()
            x.XGetWindowAttributes(display, ctypes.c_ulong(window), ctypes.byref(attributes))
            sizes[window] = attributes.width * attributes.height
        x.XSetInputFocus(display, ctypes.c_ulong(max(sizes, key=sizes.get)), 1, 0)
        x.XSync(display, 0)
