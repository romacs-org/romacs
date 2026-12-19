"""GNU's Lisp (and optional src/) commits as the upstream digest reads them (tools/lisp-upstream).

Pure functions over `git log --full-diff --no-renames --name-status -z` text: the commits that
touch lisp/ (or lisp/ and src/ with include_src), each with all its files, so a commit that
also changes src/ or test/ shows it.  Optional read-only join with an external decisions map
(full 40-hex commit SHA -> {status, reason[, romacs_commit, divergence]}) keeps unclassified
commits visible and supports filtering by status.
"""
import fnmatch
import re
from pathlib import PurePosixPath

# GNU's files that are not source we would port: generated, or build and history files.
SKIP = ('lisp/ldefs-boot.el', 'lisp/ChangeLog.*', 'lisp/*/ChangeLog.*', 'lisp/Makefile.in',
        'lisp/README', 'lisp/*/README', 'lisp/COPYING',
        'src/Makefile.in', 'src/ChangeLog.*', 'src/README', 'src/deps.mk')
# Outside listed files, the changes that mean a Lisp-only port may be incomplete.
ALSO = ('src/', 'test/', 'etc/NEWS')
STATUSES = ('applicable', 'already-solved', 'intentionally-divergent', 'deferred')
STATUS_ALIASES = {'actionable': 'applicable'}
FILTER_STATUSES = ('unclassified', 'open', 'actionable', *STATUSES)
DECISION_KEYS = frozenset({'status', 'reason', 'romacs_commit', 'divergence'})
FULL_SHA = re.compile(r'^[0-9a-f]{40}$')


def parse_log(text, include_src=False):
    """Commits from `git log -z --name-status --format=commit %H%x1f%cs%x1f%s`: a header
    record, then (STATUS, PATH) records; --no-renames leaves no two-path record."""
    prefixes = ('lisp/', 'src/') if include_src else ('lisp/',)
    commits, current = [], None
    fields = text.split('\0')
    i = 0
    while i < len(fields):
        field = fields[i].lstrip('\n')
        if field.startswith('commit '):
            hash_, date, subject = field[len('commit '):].split('\x1f', 2)
            current = dict(commit=hash_, date=date, subject=subject, files=[], other=[])
            commits.append(current)
            i += 1
        elif field and current is not None and i + 1 < len(fields):
            status, path = field, fields[i + 1]
            (current['files'] if path.startswith(prefixes) else current['other']).append(dict(status=status, path=path))
            i += 2
        else:
            i += 1
    return commits


def gnu_load_name(path):
    """The name GNU's file PATH (lisp/...) is loaded by, as our `load' takes it: its file name
    without .el, keeping the subdirectory below cedet/ and leim/, which GNU's load-path reaches
    only through it (build-aux/update-subdirs, lisp/Makefile.in SUBDIRS_SUBDIRS):
    lisp/leim/quail/greek.el is quail/greek, lisp/cedet/ede/files.el ede/files, not files."""
    parts = PurePosixPath(path.removesuffix('.el')).parts[1:]
    return '/'.join(parts[1:] if len(parts) > 2 and parts[0] in ('cedet', 'leim') else parts[-1:])


def destination(path, found, to, reachable, why=''):
    """Our file for GNU's PATH: FOUND, the one file our `load' finds by its name, else TO, a
    file the caller names because there is none or more than one (WHY), where our `load' would
    find it (REACHABLE).  A ValueError says what to do instead."""
    if not path.startswith('lisp/'):
        raise ValueError(f'{path}: only lisp/ files can be ported with merge-file; port src/ changes manually')
    name = gnu_load_name(path)
    if to is None:
        if found is None:
            raise ValueError(f'{path}: {why or f"no library {name}"}; name our file with --to')
        return found
    if found is not None and found != to:
        raise ValueError(f'{path} is our {found}; drop --to')
    if not reachable:
        raise ValueError(f'{to}: load would not find it as {name}; put {name}.el in a load-path directory')
    return to


def classify(commits, locate):
    """Each listed file's meaning to us (`ours`, `absent`, `new`, or `src`) and `local`,
    our file of its name (LOCATE gives it, or None), the skipped files dropped, and each
    commit's `also`: the ALSO areas it changes outside the listed files."""
    out = []
    for c in commits:
        files = []
        for f in c['files']:
            if any(fnmatch.fnmatch(f['path'], p) for p in SKIP):
                continue
            if f['path'].startswith('src/'):
                files.append(dict(f, local=None, ours='src'))
            else:
                local = locate(f['path'])
                is_new = bool(f['status']) and set(f['status']) == {'A'}
                files.append(dict(f, local=local, ours='new' if is_new else 'ours' if local else 'absent'))
        also = sorted({a.rstrip('/') for f in c['other'] for a in ALSO if f['path'].startswith(a)})
        out.append(dict(commit=c['commit'], date=c['date'], subject=c['subject'], files=files, also=also))
    return out


def select(commits, path=None, ours_only=False):
    """The commits with a file left after the PATH glob and, with OURS_ONLY, only files we have,
    GNU added, or src/ files (dropping commits that change only absent Lisp files)."""
    out = []
    for c in commits:
        files = [f for f in c['files'] if (not path or fnmatch.fnmatch(f['path'], path))
                 and (not ours_only or f['ours'] != 'absent')]
        if files:
            out.append(dict(c, files=files))
    return out


def normalize_status(raw, *, allowed=STATUSES):
    """Canonicalize a classification status, accepting spaces, underscores, and actionable -> applicable."""
    if not isinstance(raw, str):
        raise ValueError(f'status must be a string, one of: {", ".join(allowed)}')
    value = '-'.join(raw.strip().lower().replace('_', ' ').split())
    value = STATUS_ALIASES.get(value, value)
    if value not in allowed:
        raise ValueError(f'unknown status {raw!r}; expected one of: {", ".join(allowed)}')
    return value


def validate_decisions(data):
    """Validate an external decisions map: full 40-hex GNU commit SHA -> {status, reason[, ...]}."""
    if not isinstance(data, dict):
        raise ValueError('decisions file must be a JSON object mapping full 40-char commit SHA to {status, reason}')
    out = {}
    for sha, entry in data.items():
        if not isinstance(sha, str) or not FULL_SHA.fullmatch(sha):
            raise ValueError(f'invalid commit key {sha!r}; expected a full lowercase 40-char SHA')
        if not isinstance(entry, dict):
            raise ValueError(f'{sha[:12]}: decision must be a JSON object')
        unknown = set(entry) - DECISION_KEYS
        if unknown:
            raise ValueError(f'{sha[:12]}: unknown decision fields: {", ".join(sorted(unknown))}')
        reason = entry.get('reason')
        if not isinstance(reason, str) or not reason.strip():
            raise ValueError(f'{sha[:12]}: decision requires a non-empty reason')
        try:
            status = normalize_status(entry.get('status'))
        except ValueError as error:
            raise ValueError(f'{sha[:12]}: {error}') from None
        record = {'status': status, 'reason': reason.strip()}
        for key in ('romacs_commit', 'divergence'):
            val = entry.get(key)
            if val is not None:
                if not isinstance(val, str) or not val.strip():
                    raise ValueError(f'{sha[:12]}: {key} must be a non-empty string')
                record[key] = val.strip()
        out[sha] = record
    return out


def join_decisions(commits, decisions):
    """Read-only join attaching each commit's decision (or None when unclassified)."""
    return [dict(c, decision=decisions.get(c['commit'])) for c in commits]


def filter_decisions(commits, statuses):
    """Keep commits matching any of STATUSES (`open` matches unclassified and applicable)."""
    if not statuses:
        return commits
    wanted = set()
    for raw in statuses:
        s = normalize_status(raw, allowed=FILTER_STATUSES)
        wanted.update(('unclassified', 'applicable') if s == 'open' else (s,))
    return [c for c in commits if (c.get('decision')['status'] if c.get('decision') else 'unclassified') in wanted]


def decision_counts(commits):
    """Count commits by decision status (including unclassified)."""
    counts = {'unclassified': 0, **{s: 0 for s in STATUSES}}
    for c in commits:
        dec = c.get('decision')
        counts[dec['status'] if dec else 'unclassified'] += 1
    return counts
