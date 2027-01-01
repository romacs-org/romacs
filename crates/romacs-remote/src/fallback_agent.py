# Zero-dependency Python 3 fallback remote agent speaking RMTR v2 (Codec::Json).
import base64, errno, fcntl, grp, hashlib, json, os, platform, pty, pwd, queue
import shutil, signal, socket, stat, struct, subprocess, sys, termios, threading, time, zlib

MAGIC = b"RMTR"
DEPLOYING = sys.argv[1:] == ["deploy"]
PROTO_VER = 2
CODEC_JSON = 1
FLAG_DEFLATE = 1
MAX_FRAME = 16 * 1024 * 1024
PROC_WINDOW = 1024 * 1024
COMPRESS_THRESH = 65536
SEARCHED_BYTES = 4 * 1024 * 1024  # a longer file is not searched
BINARY_PROBE = 512  # a NUL this early tells a binary file
VC_MARKERS = ((".git", "Git"), (".hg", "Hg"), (".svn", "SVN"), (".bzr", "Bzr"))

_write_lock = threading.Lock()
_procs = {}
_procs_lock = threading.Lock()
_in_flight = {}
_in_flight_lock = threading.Lock()
_uid_cache = {}
_gid_cache = {}


def _uid_name(u):
    if u not in _uid_cache:
        try:
            _uid_cache[u] = pwd.getpwuid(u).pw_name
        except KeyError:
            _uid_cache[u] = None
    return _uid_cache[u]


def _gid_name(g):
    if g not in _gid_cache:
        try:
            _gid_cache[g] = grp.getgrgid(g).gr_name
        except KeyError:
            _gid_cache[g] = None
    return _gid_cache[g]


def _read_exact(stream, n):
    chunks = []
    rem = n
    while rem > 0:
        b = stream.read(rem)
        if not b:
            raise EOFError("short read")
        chunks.append(b)
        rem -= len(b)
    return b"".join(chunks)


def _error(code, message, number=None):
    return {"Error": {"code": code, "errno": number, "message": message}}


def _encode(obj):
    text = json.dumps(obj, separators=(",", ":"), ensure_ascii=False)
    try:
        return text.encode("utf-8")
    except UnicodeEncodeError:
        # A name that is not UTF-8. The client takes no lone surrogate.
        return text.encode("utf-8", "surrogateescape").decode("utf-8", "replace").encode("utf-8")


def _send_frame(out, obj):
    raw = _encode(obj)
    if len(raw) > MAX_FRAME and "Response" in obj:
        message = f"{len(raw)} bytes exceed the remote link's limit of {MAX_FRAME} per message"
        obj = {"Response": {"id": obj["Response"]["id"], "res": _error("Io", message)}}
        raw = _encode(obj)
    flags = 0
    if len(raw) >= COMPRESS_THRESH:
        comp = zlib.compress(raw, 1)
        if len(comp) + 64 < len(raw):
            raw = comp
            flags = FLAG_DEFLATE
    hdr = struct.pack("<IB", len(raw), flags)
    with _write_lock:
        out.write(hdr)
        out.write(raw)
        out.flush()


def _recv_frame(inp):
    hdr = _read_exact(inp, 5)
    length, flags = struct.unpack("<IB", hdr)
    if length > MAX_FRAME:
        raise ValueError("frame too large")
    body = _read_exact(inp, length)
    if flags & FLAG_DEFLATE:
        body = zlib.decompress(body)
    return json.loads(body.decode("utf-8"))


def _err_from_os(exc):
    code_map = {
        errno.ENOENT: "NotFound",
        errno.EACCES: "PermissionDenied",
        errno.EPERM: "PermissionDenied",
        errno.EEXIST: "AlreadyExists",
        errno.EISDIR: "IsDirectory",
        errno.ENOTDIR: "NotDirectory",
        errno.EINVAL: "InvalidInput",
    }
    en = getattr(exc, "errno", None)
    return _error(code_map.get(en, "Io"), str(exc), en)


def _file_kind(mode):
    if stat.S_ISLNK(mode): return "Symlink"
    if stat.S_ISDIR(mode): return "Directory"
    if stat.S_ISREG(mode): return "Regular"
    if stat.S_ISFIFO(mode): return "Fifo"
    if stat.S_ISSOCK(mode): return "Socket"
    if stat.S_ISCHR(mode): return "CharDevice"
    if stat.S_ISBLK(mode): return "BlockDevice"
    return "Other"


def _stat_attr(path, follow):
    try:
        st = os.stat(path) if follow else os.lstat(path)
    except OSError as e:
        if e.errno in (errno.ENOENT, errno.ENOTDIR):
            return None
        raise
    target = None
    if stat.S_ISLNK(st.st_mode):
        try:
            target = os.readlink(path)
        except OSError:
            target = None
    return {
        "kind": _file_kind(st.st_mode),
        "symlink_target": target,
        "nlinks": st.st_nlink,
        "uid": st.st_uid,
        "gid": st.st_gid,
        "atime_sec": int(st.st_atime),
        "atime_nsec": int(st.st_atime_ns % 1_000_000_000),
        "mtime_sec": int(st.st_mtime),
        "mtime_nsec": int(st.st_mtime_ns % 1_000_000_000),
        "ctime_sec": int(st.st_ctime),
        "ctime_nsec": int(st.st_ctime_ns % 1_000_000_000),
        "size": st.st_size,
        "mode": st.st_mode,
        "inode": st.st_ino,
        "dev": st.st_dev,
    }


def _find_vc(path):
    cur = path if os.path.isdir(path) else os.path.dirname(path)
    while cur:
        for marker, kind in VC_MARKERS:
            if os.path.exists(os.path.join(cur, marker)):
                return cur, kind
        parent = os.path.dirname(cur)
        if parent == cur:
            break
        cur = parent
    return None, None


def _handle_read_dir(path, with_attrs):
    entries = []
    users = {}
    groups = {}
    if with_attrs:
        for sp in (".", ".."):
            a = _stat_attr(os.path.join(path, sp), False)
            if a:
                un = _uid_name(a["uid"])
                gn = _gid_name(a["gid"])
                if un is not None: users[a["uid"]] = un
                if gn is not None: groups[a["gid"]] = gn
            entries.append({"name": sp, "attr": a})
    with os.scandir(path) as it:
        for de in it:
            a = None
            if with_attrs:
                try:
                    a = _stat_attr(de.path, False)
                    if a:
                        un = _uid_name(a["uid"])
                        gn = _gid_name(a["gid"])
                        if un is not None: users[a["uid"]] = un
                        if gn is not None: groups[a["gid"]] = gn
                except OSError:
                    a = None
            entries.append({"name": de.name, "attr": a})
    entries.sort(key=lambda e: e["name"])
    return {
        "DirListing": {
            "entries": entries,
            "uid_names": list(users.items()),
            "gid_names": list(groups.items()),
            "watched": False,
        }
    }


def _handle_read_file(path, offset, max_bytes, if_hash):
    with open(path, "rb") as f:
        st = os.fstat(f.fileno())
        if offset:
            f.seek(offset)
        # A longer reply could not be sent; one this long already cannot.
        data = f.read(MAX_FRAME if max_bytes is None else min(max_bytes, MAX_FRAME))
    digest = hashlib.sha256(data).digest()
    want = base64.b64decode(if_hash) if if_hash is not None else None
    unchanged = want is not None and want == digest
    return {
        "FileData": {
            "data": "" if unchanged else base64.b64encode(data).decode("ascii"),
            "total_size": st.st_size,
            "mtime_sec": int(st.st_mtime),
            "mtime_nsec": int(st.st_mtime_ns % 1_000_000_000),
            "sha256": base64.b64encode(digest).decode("ascii"),
            "unchanged": unchanged,
            "watched": False,
        }
    }


def _check_agent(path, cancel_ev):
    # EOF ends stdio after the greeting, even on a working agent.
    with subprocess.Popen([path, "stdio"], stdin=subprocess.DEVNULL,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as probe:
        cancel_ev.proc = probe
        if cancel_ev.is_set():
            probe.kill()
        try:
            out, err = probe.communicate(timeout=5)
        except subprocess.TimeoutExpired as exc:
            probe.kill()
            probe.wait()
            detail = (exc.stderr or b"").decode(errors="replace").strip()
            raise OSError(f"Agent startup timed out: {detail}") from exc
        if cancel_ev.is_set():
            raise OSError("Agent deployment cancelled")
        if not out.startswith(MAGIC):
            detail = err.decode(errors="replace").strip()
            raise OSError(f"Agent did not send RMTR: {detail}")


def _replace_file(path, data, mode, group, cancel_ev):
    """Write DATA beside PATH, then put it there. A GROUP it must have comes
    before the bits of MODE for a group."""
    parent = os.path.dirname(path) or "."
    tmp = os.path.join(parent, f".{os.path.basename(path)}.romacs-tmp-{os.getpid()}-{time.time_ns()}")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o644 if mode is None else mode & 0o700)
    try:
        with os.fdopen(fd, "wb") as stream:
            stream.write(data)
            stream.flush()
            if group is not None and os.fstat(fd).st_gid != group:
                os.fchown(fd, -1, group)
            if mode is not None:
                os.fchmod(fd, mode)
        if DEPLOYING:
            _check_agent(tmp, cancel_ev)
        os.replace(tmp, path)
    except Exception:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def _keep_group(path, meta):
    """Give the copy at PATH the group of META's file, or that group's bits to nobody."""
    if os.stat(path).st_gid == meta.st_gid:
        return
    mode = stat.S_IMODE(meta.st_mode)
    try:
        os.chown(path, -1, meta.st_gid)
    except OSError:
        mode &= ~0o070
    os.chmod(path, mode)


def _handle_write_file(path, data_b64, offset, append, atomic, mode, cancel_ev):
    data = base64.b64decode(data_b64)
    replace = atomic and not append and offset is None
    meta = None
    if replace and not DEPLOYING:
        link = os.path.islink(path)
        if link:
            path = os.path.realpath(path)
        try:
            meta = os.stat(path)
        except FileNotFoundError:
            if link:
                raise
        replace = meta is None or (meta.st_nlink == 1 and meta.st_uid == os.geteuid())
    if replace:
        kept = stat.S_IMODE(meta.st_mode) if meta and mode is None else mode
        try:
            _replace_file(path, data, kept, meta.st_gid if meta else None, cancel_ev)
        except OSError as e:
            # The directory takes no new file, or a new file not the group.
            if meta is None or e.errno not in (errno.EACCES, errno.EPERM, errno.EROFS):
                raise
            replace = False
    if not replace:
        flags = os.O_WRONLY | os.O_CREAT | (os.O_APPEND if append else (0 if offset is not None else os.O_TRUNC))
        fd = os.open(path, flags, mode if mode is not None else 0o644)
        with os.fdopen(fd, "wb") as stream:
            if offset is not None:
                stream.seek(offset)
            stream.write(data)
    return {"WriteOk": {"written": len(data), "attr": _stat_attr(path, True)}}


def _handle_exec(p, cancel_ev):
    env = os.environ.copy()
    for k, v in p["env"]:
        env[k] = v
    stdin_bytes = base64.b64decode(p["stdin"]) if p["stdin"] is not None else None
    proc = subprocess.Popen(
        [p["program"]] + p["args"],
        cwd=p["cwd"],
        env=env,
        stdin=subprocess.PIPE if stdin_bytes is not None else subprocess.DEVNULL,
        stdout=subprocess.PIPE if p["capture_stdout"] else subprocess.DEVNULL,
        stderr=subprocess.PIPE if p["capture_stderr"] else subprocess.DEVNULL,
    )
    # The main loop kills it on a cancel, which may have come already.
    cancel_ev.proc = proc
    if cancel_ev.is_set():
        proc.kill()
        proc.wait()
        return _error("Cancelled", "Remote command cancelled")
    stdout, stderr = proc.communicate(stdin_bytes)
    if cancel_ev.is_set():
        return _error("Cancelled", "Remote command cancelled")
    rc = proc.returncode
    return {
        "Exec": {
            "exit_code": rc if rc >= 0 else None,
            "signal": -rc if rc < 0 else None,
            "stdout": base64.b64encode(stdout or b"").decode("ascii"),
            "stderr": base64.b64encode(stderr or b"").decode("ascii"),
        }
    }


class _Window:
    """How much of a process's output the client has yet to acknowledge."""

    def __init__(self):
        self._owed = 0
        self._closed = False
        self._changed = threading.Condition()

    def wait(self):
        """Wait for room. False once nobody will make any."""
        with self._changed:
            self._changed.wait_for(lambda: self._closed or self._owed < PROC_WINDOW)
            return not self._closed

    def add(self, count):
        with self._changed:
            self._owed = max(0, self._owed + count)
            self._changed.notify_all()

    def close(self):
        with self._changed:
            self._closed = True
            self._changed.notify_all()


def _write_input(out, entry):
    """Write a process's queued input, answering each call once it is taken."""
    master, stdin = entry["master"], entry["proc"].stdin
    while True:
        item = entry["input"].get()
        if item is None:
            # The process ended. Nothing else writes here, so the number of a
            # closed descriptor cannot come to mean another.
            try:
                stdin.close() if master is None else os.close(master)
            except OSError:
                pass
            return
        rid, data, eof = item
        try:
            if master is None:
                stdin.write(data)
                stdin.flush()
                if eof:
                    stdin.close()
            else:
                data += b"\x04" if eof else b""
                while data:
                    data = data[os.write(master, data):]
            res = "Ok"
        except ValueError:
            res = _error("Io", "Process stdin already closed")
        except OSError as e:
            res = _err_from_os(e)
        _send_frame(out, {"Response": {"id": rid, "res": res}})


def _queue_input(out, rid, p):
    with _procs_lock:
        entry = _procs.get(p["proc_id"])
        if entry:
            entry["input"].put((rid, base64.b64decode(p["data"]), p["eof"]))
            return
    _send_frame(out, {"Response": {"id": rid, "res": _error("NotFound", "Unknown remote process")}})


def _handle_proc_spawn(out, rid, p):
    env = os.environ.copy()
    for k, v in p["env"]:
        env[k] = v
    pty_size = p.get("pty")
    tty_name = None
    master_fd = None
    if pty_size is not None:
        cols, rows = pty_size
        master_fd, slave_fd = pty.openpty()
        try:
            tty_name = os.ttyname(slave_fd)
        except OSError:
            tty_name = None
        try:
            fcntl.ioctl(slave_fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
        except OSError:
            pass
        proc = subprocess.Popen(
            [p["program"]] + p["args"],
            cwd=p["cwd"],
            env=env,
            stdin=slave_fd,
            stdout=slave_fd,
            stderr=slave_fd,
            start_new_session=True,
            close_fds=True,
        )
        os.close(slave_fd)
    else:
        proc = subprocess.Popen(
            [p["program"]] + p["args"],
            cwd=p["cwd"],
            env=env,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            start_new_session=True,
        )
    with _procs_lock:
        entry = {"proc": proc, "master": master_fd, "input": queue.Queue(), "window": _Window()}
        _procs[rid] = entry
    window = entry["window"]
    threading.Thread(target=_write_input, args=(out, entry), daemon=True).start()

    def _pump_fd(fd, is_err):
        try:
            while window.wait():
                data = os.read(fd, 16384)
                if not data:
                    break
                window.add(len(data))
                _send_frame(out, {"Event": {"ProcOutput": {"proc_id": rid, "stderr": is_err, "data": base64.b64encode(data).decode("ascii")}}})
        except OSError:
            pass

    readers = []
    if master_fd is not None:
        t = threading.Thread(target=_pump_fd, args=(master_fd, False), daemon=True)
        t.start()
        readers.append(t)
    else:
        if proc.stdout:
            t = threading.Thread(target=_pump_fd, args=(proc.stdout.fileno(), False), daemon=True)
            t.start()
            readers.append(t)
        if proc.stderr:
            t = threading.Thread(target=_pump_fd, args=(proc.stderr.fileno(), bool(p.get("separate_stderr"))), daemon=True)
            t.start()
            readers.append(t)

    def _reaper():
        for t in readers:
            t.join()
        rc = proc.wait()
        with _procs_lock:
            del _procs[rid]
            entry["input"].put(None)
        _send_frame(out, {"Event": {"ProcExit": {"proc_id": rid, "exit_code": rc if rc >= 0 else None, "signal": -rc if rc < 0 else None}}})

    threading.Thread(target=_reaper, daemon=True).start()
    return {"ProcSpawned": {"pid": proc.pid, "tty_name": tty_name}}


class _Cancelled(Exception):
    """The caller of a walk gave up on it."""


def _go_on(cancel_ev):
    if cancel_ev.is_set():
        raise _Cancelled


def _read_text(f):
    """What the unbuffered F holds, or None if it is binary or too long to search.
    Of a binary file no more is read than tells it."""
    raw = bytearray()
    while len(raw) <= SEARCHED_BYTES:
        probing = len(raw) < BINARY_PROBE
        most = BINARY_PROBE if probing else SEARCHED_BYTES + 1
        more = f.read(min(256 * 1024, most - len(raw)))
        if not more:
            return raw
        if probing and b"\x00" in more:
            return None
        raw += more
    return None


def _handle_grep(root, pattern, ci, max_matches, cancel_ev):
    needle = pattern.lower() if ci else pattern
    matches = []
    for dp, dns, fns in os.walk(root):
        _go_on(cancel_ev)
        dns[:] = [d for d in dns if d not in (".git", "target", "node_modules")]
        for fn in fns:
            _go_on(cancel_ev)
            full = os.path.join(dp, fn)
            try:
                st = os.lstat(full)
                if not stat.S_ISREG(st.st_mode) or st.st_size > SEARCHED_BYTES:
                    continue
                with open(full, "rb", buffering=0) as f:
                    raw = _read_text(f)
                if raw is None:
                    continue
                text = raw.decode("utf-8", errors="ignore")
            except OSError:
                continue
            rel = os.path.relpath(full, root)
            for idx, line in enumerate(text.splitlines(), 1):
                hay = line.lower() if ci else line
                col = hay.find(needle)
                if col >= 0:
                    matches.append({"path": rel, "line": idx, "column": col + 1, "text": line[:240]})
                    if len(matches) >= max_matches:
                        return {"GrepMatches": matches}
    return {"GrepMatches": matches}


def _make_link(make, p):
    """Make the link P asks for. What it replaces stays when MAKE fails."""
    path = p["link_path"]
    if not p["replace"] or not os.path.lexists(path) or (os.path.isdir(path) and not os.path.islink(path)):
        make(p["target"], path)
        return "Ok"
    tmp = os.path.join(os.path.dirname(path), f".romacs-tmp-{os.getpid()}-{time.time_ns()}")
    make(p["target"], tmp)
    try:
        os.replace(tmp, path)
    finally:
        # Still there when both were one file already.
        if os.path.lexists(tmp):
            os.unlink(tmp)
    return "Ok"


def _dispatch(out, rid, op, cancel_ev):
    try:
        if op == "Ping":
            return "Pong"
        if op == "SystemProcesses":
            return {"SysProcs": []}
        if not isinstance(op, dict) or len(op) != 1:
            return _error("InvalidInput", "bad request")
        kind, p = next(iter(op.items()))
        if kind == "Hello":
            u = os.getuid()
            g = os.getgid()
            return {"Hello": {
                "server_version": PROTO_VER, "uid": u, "gid": g,
                "user": _uid_name(u) or os.environ.get("USER", str(u)),
                "home": os.path.expanduser("~"), "hostname": socket.gethostname(),
                "os": sys.platform, "arch": platform.machine(), "pid": os.getpid(),
                "capabilities": 1 | 8 | 16, "daemon_epoch": 1, "backend": "python3-fallback",
            }}
        if kind == "Stat":
            return {"Stat": {"attr": _stat_attr(p["path"], p["follow_links"]), "watched": False}}
        if kind == "Access":
            m = p["mode"]
            flags = os.F_OK | (os.R_OK if m & 4 else 0) | (os.W_OK if m & 2 else 0) | (os.X_OK if m & 1 else 0)
            return {"Bool": os.access(p["path"], flags)}
        if kind == "Truename":
            return {"Text": os.path.realpath(p["path"])}
        if kind == "ReadLink":
            try:
                return {"OptText": os.readlink(p["path"])}
            except OSError:
                return {"OptText": None}
        if kind == "OpenProbe":
            path = p["path"]
            attr = _stat_attr(path, False)
            canon = os.path.realpath(path)
            readable = os.access(path, os.R_OK)
            writable = os.access(path, os.W_OK) if attr is not None else os.access(os.path.dirname(path) or "/", os.W_OK)
            vc_root, vc_kind = _find_vc(canon) if p["find_vc"] else (None, None)
            probe = {"attr": attr, "truename": canon, "readable": readable, "writable": writable, "vc_root": vc_root, "vc_kind": vc_kind}
            return {"OpenProbe": {"probe": probe, "watched": False}}
        if kind == "ReadDir":
            return _handle_read_dir(p["path"], p["with_attrs"])
        if kind == "ReadFile":
            return _handle_read_file(p["path"], p["offset"], p["max_bytes"], p["if_hash_differs"])
        if kind == "WriteFile":
            return _handle_write_file(p["path"], p["data"], p["offset"], p["append"], p["atomic"], p["mode"], cancel_ev)
        if kind == "Mkdir":
            if p["parents"]:
                os.makedirs(p["path"], exist_ok=True)
            else:
                os.mkdir(p["path"])
            if p["mode"] is not None:
                os.chmod(p["path"], p["mode"])
            return "Ok"
        if kind == "Remove":
            if p["recursive"]:
                shutil.rmtree(p["path"])
            elif p["is_dir"]:
                os.rmdir(p["path"])
            else:
                os.unlink(p["path"])
            return "Ok"
        if kind == "Rename":
            if not p["replace"] and os.path.exists(p["to"]):
                return _error("AlreadyExists", "File already exists", errno.EEXIST)
            os.replace(p["from"], p["to"])
            return "Ok"
        if kind == "Copy":
            if not p["replace"] and os.path.exists(p["to"]):
                return _error("AlreadyExists", "File already exists", errno.EEXIST)
            if p["preserve_time"]:
                shutil.copy2(p["from"], p["to"])
                _keep_group(p["to"], os.stat(p["from"]))
            else:
                shutil.copyfile(p["from"], p["to"])
            return "Ok"
        if kind == "Symlink":
            return _make_link(os.symlink, p)
        if kind == "HardLink":
            return _make_link(os.link, p)
        if kind == "SetModes":
            os.chmod(p["path"], p["mode"])
            return "Ok"
        if kind == "SetTimes":
            os.utime(p["path"], ns=(p["atime_sec"] * 1_000_000_000 + p["atime_nsec"], p["mtime_sec"] * 1_000_000_000 + p["mtime_nsec"]))
            return "Ok"
        if kind == "StatVfs":
            st = os.statvfs(p["path"])
            return {"FsInfo": {"total": st.f_blocks * st.f_frsize, "free": st.f_bfree * st.f_frsize, "avail": st.f_bavail * st.f_frsize}}
        if kind == "ResolveExecPath":
            dirs = [d for d in os.environ.get("PATH", "").split(os.pathsep) if d]
            for extra in p["extra_paths"]:
                if extra not in dirs and os.path.isdir(extra):
                    dirs.append(extra)
            return {"TextList": dirs}
        if kind == "Exec":
            return _handle_exec(p, cancel_ev)
        if kind == "ProcSpawn":
            return _handle_proc_spawn(out, rid, p)
        if kind == "ProcAck":
            with _procs_lock:
                entry = _procs.get(p["proc_id"])
            if entry:
                entry["window"].add(-p["bytes"])
            return "Ok"
        if kind == "ProcResize":
            with _procs_lock:
                entry = _procs.get(p["proc_id"])
            if entry and entry["master"] is not None:
                fcntl.ioctl(entry["master"], termios.TIOCSWINSZ, struct.pack("HHHH", p["rows"], p["cols"], 0, 0))
            return "Ok"
        if kind == "ProcSignal":
            with _procs_lock:
                entry = _procs.get(p["proc_id"])
            if entry:
                try:
                    os.killpg(entry["proc"].pid, p["signal"])
                except OSError:
                    pass
            return "Ok"
        if kind == "WatchAdd":
            return _error("Unsupported", "inotify requires native romacs-remote")
        if kind == "WatchRemove":
            return "Ok"
        if kind == "Grep":
            return _handle_grep(p["root"], p["pattern"], p["case_insensitive"], p["max_matches"], cancel_ev)
        return _error("Unsupported", f"Unknown op {kind}")
    except _Cancelled:
        return _error("Cancelled", "Remote search cancelled")
    except OSError as e:
        return _err_from_os(e)
    except Exception as e:
        return _error("Io", str(e))


def _cancel(ev):
    """End the call of cancel event EV, and the command it runs."""
    ev.set()
    if getattr(ev, "proc", None):
        ev.proc.kill()


def _end_children():
    """The client is gone: end what runs for it."""
    with _in_flight_lock:
        for ev in _in_flight.values():
            _cancel(ev)
    with _procs_lock:
        for entry in _procs.values():
            entry["proc"].terminate()


def main():
    inp = sys.stdin.buffer
    out = sys.stdout.buffer
    out.write(MAGIC + struct.pack("<HB", PROTO_VER, CODEC_JSON))
    out.flush()
    hdr = _read_exact(inp, 7)
    if hdr[:4] != MAGIC:
        return
    # Push unsolicited Hello (id 0) immediately for 0-RTT connect.
    _send_frame(out, {"Response": {"id": 0, "res": _dispatch(out, 0, {"Hello": {}}, threading.Event())}})
    while True:
        try:
            frame = _recv_frame(inp)
        except EOFError:
            break
        if "Cancel" in frame:
            cid = frame["Cancel"]["id"]
            with _in_flight_lock:
                ev = _in_flight.get(cid)
            if ev:
                _cancel(ev)
            # The caller will never know the process a spawn started.
            with _procs_lock:
                entry = _procs.get(cid)
            if entry:
                entry["window"].close()
                entry["proc"].kill()
            continue
        req = frame.get("Request")
        if not req:
            continue
        rid = req["id"]
        op = req["op"]
        if isinstance(op, dict) and "ProcInput" in op:
            _queue_input(out, rid, op["ProcInput"])
            continue
        blocking = isinstance(op, dict) and next(iter(op.keys())) in ("Exec", "Grep", "ReadFile", "WriteFile")
        if blocking:
            ev = threading.Event()
            with _in_flight_lock:
                _in_flight[rid] = ev
            def _worker(r=rid, o=op, e=ev):
                res = _dispatch(out, r, o, e)
                with _in_flight_lock:
                    _in_flight.pop(r, None)
                _send_frame(out, {"Response": {"id": r, "res": res}})
            threading.Thread(target=_worker, daemon=not DEPLOYING).start()
        else:
            res = _dispatch(out, rid, op, threading.Event())
            _send_frame(out, {"Response": {"id": rid, "res": res}})


if __name__ == "__main__":
    try:
        main()
    finally:
        _end_children()
