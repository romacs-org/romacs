"""A disk that stalls on demand: a read-only file system this process serves
through /dev/fuse, for a live harness to put files on.

A program's system calls reach it through the kernel, whatever library makes
them, so nothing can go around it: an LD_PRELOAD shim would miss rustix,
which makes its calls without libc.  A call that waits for it waits in the
kernel, as one on a stalled disk does: no signal ends it (an interrupt the
kernel passes on is ignored), and the scheduler shows it asleep.

`stall' arms one window: it opens at the next request, and every request
that arrives in it is answered when it closes, as when a disk stops and
then comes back.  Nothing the kernel asks is cached, so each call asks.
Each request is kept in `requests', with the thread that made it.

The protocol is linux/fuse.h's, at the minor version MINOR; fusermount3
mounts it, and unmounts it itself if this process ends without `close'.
"""
import array
import errno
import os
from pathlib import Path
import re
import shutil
import socket
import stat
import struct
import subprocess
import threading
import time

MINOR = 31
IN_HEADER = struct.Struct('<IIQQIIIHH')
OUT_HEADER = struct.Struct('<IiQ')
ATTR = struct.Struct('<QQQQQQIIIIIIIIII')
NAMES = {1: 'lookup', 3: 'getattr', 5: 'readlink', 14: 'open', 15: 'read', 17: 'statfs', 22: 'getxattr',
         23: 'listxattr', 25: 'flush', 27: 'opendir', 28: 'readdir', 34: 'access',
         39: 'ioctl', 52: 'statx'}
# Requests the kernel wants no answer to: forget, interrupt, batch-forget.
SILENT = (2, 36, 42)
# Requests no call waits for: a last close's, sent after it returned.
UNWAITED = (18, 29)
DIRECT_IO = 1  # FOPEN_DIRECT_IO: a read asks the disk, not the page cache
REQUEST_MAX = 1 << 20


def available():
    """Whether this machine lets this user mount one; else why not."""
    if not os.access('/dev/fuse', os.R_OK | os.W_OK):
        return 'no access to /dev/fuse'
    return None if shutil.which('fusermount3') else 'no fusermount3'


class Unavailable(RuntimeError):
    """The machine refused the mount (a sandbox, a mount limit)."""


def mounts_in(tree):
    """The mount points in TREE, itself too."""
    tree = Path(tree).resolve()
    points = [re.sub(r'\\([0-7]{3})', lambda octal: chr(int(octal[1], 8)), line.split()[4])
              for line in Path('/proc/self/mountinfo').read_text(errors='surrogateescape').splitlines()]
    return [point for point in points if Path(point).is_relative_to(tree)]


def remove_tree(tree):
    """Remove TREE, which nothing uses any more, unless something is still
    mounted in it.  Why it is still there, else None."""
    for _ in range(5):  # a process just stopped can still leave a file
        if mounted := mounts_in(tree):
            return f'still mounted: {", ".join(mounted)}'
        shutil.rmtree(tree, ignore_errors=True)
        if not tree.exists():
            return None
        time.sleep(.2)
    return 'files in it would not go'


class Node:
    def __init__(self, number, path, content):
        self.number, self.path, self.content = number, path, content
        self.children = {} if content is None else None


class SlowDisk:
    """FILES ({relative path: bytes}) mounted at MOUNT, a directory made here."""

    def __init__(self, mount, files):
        self.mount, self.requests, self.born = Path(mount), [], int(time.time())
        self.nodes = [None, Node(1, '', None)]
        for path, content in files.items():
            self.add(path, content)
        self.lock, self.seconds, self.until = threading.Lock(), None, 0
        self.mount.mkdir()
        try:
            self.fd = self.attach()
        except BaseException:  # an interrupt too: a mount made by now goes
            self.unmount(check=False)
            raise
        self.server = threading.Thread(target=self.serve, name='slow-disk', daemon=True)
        self.server.start()

    def add(self, path, content):
        node = self.nodes[1]
        parts = path.split('/')
        for depth, name in enumerate(parts):
            if name not in node.children:
                leaf = depth == len(parts) - 1
                child = Node(len(self.nodes), '/'.join(parts[:depth + 1]), content if leaf else None)
                self.nodes.append(child)
                node.children[name] = child
            node = node.children[name]

    def attach(self):
        """The mount's descriptor, which fusermount3 opens and sends."""
        self.keeper, theirs = socket.socketpair()
        self.mounter = subprocess.Popen(
            ['fusermount3', '-o', 'ro,nosuid,nodev,auto_unmount,fsname=slow-disk,subtype=slow-disk', '--', str(self.mount)],
            pass_fds=[theirs.fileno()], env=dict(os.environ, _FUSE_COMMFD=str(theirs.fileno())))
        theirs.close()
        self.keeper.settimeout(10)
        fds = array.array('i')
        _, ancillary, _, _ = self.keeper.recvmsg(1, socket.CMSG_SPACE(fds.itemsize))
        for _, _, data in ancillary:
            fds.frombytes(data)
        if len(fds) != 1:
            raise Unavailable(f'fusermount3 mounted nothing at {self.mount}')
        return fds[0]

    def unmount(self, check=True):
        subprocess.run(['fusermount3', '-u', '-z', '--', str(self.mount)], check=check, capture_output=not check, timeout=10)
        self.keeper.close()
        self.mounter.wait(timeout=10)

    def close(self):
        """Unmount."""
        self.release()
        self.unmount()
        self.server.join(timeout=10)
        os.close(self.fd)

    # --- the stall

    def stall(self, seconds):
        """The next request opens a window of SECONDS; `requests' starts over."""
        with self.lock:
            self.requests, self.seconds, self.until = [], seconds, 0

    def release(self):
        """No window from here on, but one open now runs out."""
        with self.lock:
            self.seconds = None

    def closes(self, now):
        """When the window a request arriving at NOW falls in closes."""
        with self.lock:
            if self.seconds is not None and not self.until:
                self.until = now + self.seconds
            return self.until

    # --- the file system

    def serve(self):
        while True:
            try:
                request = os.read(self.fd, REQUEST_MAX)
            except OSError as error:
                if error.errno in (errno.EINTR, errno.ENOENT, errno.EAGAIN):
                    continue
                return  # ENODEV: unmounted
            _, op, unique, number, _, _, thread, _, _ = IN_HEADER.unpack_from(request)
            if op in SILENT:
                continue
            body = request[IN_HEADER.size:]
            answer = self.answer(op, number, body)
            if op != 26 and op not in UNWAITED:
                self.wait(op, number, body, thread)
            code, data = (answer, b'') if isinstance(answer, int) else (0, answer)
            try:
                os.write(self.fd, OUT_HEADER.pack(OUT_HEADER.size + len(data), -code, unique) + data)
            except OSError as error:
                if error.errno != errno.ENOENT:  # its caller was killed
                    return

    def wait(self, op, number, body, thread):
        arrived = time.time()
        path = self.nodes[number].path
        if op == 1:
            path = '/'.join(filter(None, [path, os.fsdecode(body.split(b'\0')[0])]))
        record = {'op': NAMES.get(op, str(op)), 'path': path, 'thread': thread, 'name': thread_name(thread), 'arrived': arrived}
        self.requests.append(record)
        until = self.closes(arrived)
        while time.time() < until:
            time.sleep(max(0, until - time.time()))
        record['seconds'] = round(time.time() - arrived, 3)

    def answer(self, op, number, body):
        """The reply's bytes, or an errno."""
        node = self.nodes[number]
        if op == 26:
            readahead = struct.unpack_from('<IIII', body)[2]
            return struct.pack('<IIIIHHIIHHII', 7, MINOR, readahead, 0, 16, 12, 4096, 1, 0, 0, 0, 0) + bytes(24)
        if op == 1:
            child = (node.children or {}).get(os.fsdecode(body.split(b'\0')[0]))
            return errno.ENOENT if child is None else struct.pack('<QQQQII', child.number, 0, 0, 0, 0, 0) + self.attr(child)
        if op == 3:
            return struct.pack('<QII', 0, 0, 0) + self.attr(node)
        if op in (14, 27):
            return struct.pack('<QIi', 0, DIRECT_IO if op == 14 else 0, 0)
        if op in (15, 28):
            offset, size = struct.unpack_from('<QI', body, 8)
            return node.content[offset:offset + size] if op == 15 else self.listing(node, offset, size)
        if op == 17:
            return struct.pack('<QQQQQIIII', 1024, 512, 512, len(self.nodes), 0, 4096, 255, 4096, 0) + bytes(24)
        return b'' if op in (18, 25, 29) else errno.ENOSYS

    def attr(self, node):
        directory = node.content is None
        size = 0 if directory else len(node.content)
        mode = stat.S_IFDIR | 0o755 if directory else stat.S_IFREG | 0o644
        return ATTR.pack(node.number, size, (size + 511) // 512, self.born, self.born, self.born, 0, 0, 0,
                         mode, 2 if directory else 1, os.getuid(), os.getgid(), 0, 4096, 0)

    @staticmethod
    def listing(node, offset, size):
        out = b''
        for position, (name, child) in enumerate(node.children.items(), 1):
            if position <= offset:
                continue
            raw = os.fsencode(name)
            kind = (stat.S_IFDIR if child.content is None else stat.S_IFREG) >> 12
            entry = struct.pack('<QQII', child.number, position, len(raw), kind) + raw
            entry += bytes(-len(entry) % 8)
            if len(out) + len(entry) > size:
                break
            out += entry
        return out


def thread_name(thread):
    """The name of THREAD, a kernel thread id; none once it is gone."""
    try:
        return Path(f'/proc/{thread}/comm').read_text().strip()
    except OSError:
        return None
