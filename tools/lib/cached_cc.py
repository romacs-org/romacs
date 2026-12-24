"""Run `cc` and `c++` through sccache in a build's environment.

Cargo's RUSTC_WRAPPER, and the cc crate that follows it, cache what they
compile. A makefile that a build script starts calls `cc` itself: MuPDF's takes
about 680 CPU seconds in every build. A directory first on PATH holds links
named `cc` and `c++` to sccache, which runs the compiler of that name found
further along PATH. `sccache cc`, as the cc crate calls it, skips the link the
same way and shares the same cache entries, and a link step passes through.
A compiler named by its path in CC, CXX or Cargo's configuration is not on
this route and runs as before.
"""
import os
import pathlib
import shutil

COMPILERS = ('cc', 'c++')


def through_sccache(environment, sccache, directory):
    """ENVIRONMENT with DIRECTORY, made here for the links, first on its PATH.

    It is returned as it is without a program named sccache, which finds the
    real compiler by that name, or without a real `cc` and `c++` on PATH:
    sccache would then start its own link again without end."""
    program, path = shutil.which(sccache), environment['PATH']
    if not (program and pathlib.Path(program).resolve().name == 'sccache'
            and all(shutil.which(name, path=path) for name in COMPILERS)):
        return environment
    directory.mkdir()
    for name in COMPILERS:
        (directory / name).symlink_to(program)
    return dict(environment, PATH=f'{directory}{os.pathsep}{path}')
