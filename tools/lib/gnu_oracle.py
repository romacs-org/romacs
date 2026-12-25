#!/usr/bin/env python3
"""The GNU Emacs a person names to record an answer or compare with by hand.

    gnu_oracle.py check            print the binary's identity
    gnu_oracle.py path             print its path

Either exits 1 unless the binary is GNU at PIN.

It is the absolute path in $ROMACS_GNU_ORACLE: no default and no PATH lookup,
so a distribution's build is never recorded by accident. Its identity comes
from the binary, whose loadup.el freezes `emacs-repository-version' into the
dump. No test needs one. Recorders call `require()` once and record what it
returns.
"""
import hashlib
import json
import os
import pathlib
import subprocess
import sys

ENV = "ROMACS_GNU_ORACLE"
# The GNU commit the recorded answers come from; tools/build-gnu-oracle.sh builds it.
PIN = "45b0f7699df36b3849edc3bdef37d4cb9e75b9ea"
PROBE = ("(princ (json-serialize (list (cons 'revision (or emacs-repository-version \"\"))"
         " (cons 'version emacs-version))))")


class OracleError(SystemExit):
    """A refusal: the recording oracle is absent, ambiguous or not at PIN."""

    def __init__(self, message):
        super().__init__(f"gnu_oracle: REFUSED: {message}")


def path(environ=None):
    """The oracle executable named by $ROMACS_GNU_ORACLE, or a refusal."""
    value = (os.environ if environ is None else environ).get(ENV)
    if not value:
        raise OracleError(f"${ENV} is unset; set it to the absolute path of GNU Emacs "
                          f"at {PIN} (see tools/build-gnu-oracle.sh)")
    p = pathlib.Path(value)
    if not p.is_absolute():
        raise OracleError(f"${ENV}={value!r} is not an absolute path")
    if not (p.is_file() and os.access(p, os.X_OK)):
        raise OracleError(f"${ENV}={value!r} is not an executable file")
    return p


def identity(binary):
    """What the binary itself reports, plus the digest of the file that ran."""
    env = {"PATH": "/usr/bin:/bin", "HOME": os.environ.get("TMPDIR", "/tmp"), "LANG": "C.UTF-8"}
    r = subprocess.run([str(binary), "-Q", "--batch", "--eval", PROBE],
                       capture_output=True, text=True, env=env, timeout=600)  # a hang, not a slow start
    if r.returncode != 0:
        raise OracleError(f"{binary} exited {r.returncode}: {r.stderr.strip()[-300:]}")
    try:
        reply = json.loads(r.stdout)
    except json.JSONDecodeError as error:
        raise OracleError(f"{binary} printed no identity: {r.stdout[-200:]!r}") from error
    real = pathlib.Path(binary).resolve()
    return dict(path=str(binary), resolved=str(real), revision=reply["revision"],
                version=reply["version"], sha256=hashlib.sha256(real.read_bytes()).hexdigest())


def require(binary=None):
    """The identity of the oracle, or of BINARY; a refusal unless it is at PIN."""
    ident = identity(binary or path())
    if ident["revision"] != PIN:
        raise OracleError(f"{ident['path']} reports emacs-repository-version "
                          f"{ident['revision'] or '<none>'!r}, not {PIN}")
    return ident


def main(argv):
    if argv not in (["check"], ["path"]):
        print(__doc__, file=sys.stderr)
        return 2
    ident = require()
    print(json.dumps(ident, indent=2) if argv == ["check"] else ident["path"])
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
