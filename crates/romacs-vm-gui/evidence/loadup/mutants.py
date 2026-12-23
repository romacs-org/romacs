#!/usr/bin/env python3
"""Mutation proof for the loadup lane's guards.

    mutants.py ROOT

Each mutant edits one source file the way a plausible regression would, asserts
the edit applied (a mutant that fails to apply is indistinguishable from a
surviving one, rule 22), runs the named test, and requires it to FAIL with a
panic at the named assertion line. The source is restored after each mutant.
"""
import subprocess, sys, re
from pathlib import Path

root = Path(sys.argv[1]).resolve()
SRC = 'crates/romacs-vm-gui/src/'
# (name, file, old, new, test filter, file:line-pattern of the target assertion)
MUTANTS = [
    ('site failure ends the drive (GNU dump regime at file level)', 'loadup.rs',
     "     (if (memq (car romacs-loadup--error) '(file-error file-missing))\n         (signal (car romacs-loadup--error) (cdr romacs-loadup--error)))",
     "     (signal (car romacs-loadup--error) (cdr romacs-loadup--error))",
     'loadup::tests::failed_form_ends_its_file_but_not_the_drive', r'form_failures'),
    ('wrapper swallows file-error (loadup handler never runs)', 'loadup.rs',
     "(memq (car romacs-loadup--error) '(file-error file-missing))",
     "(memq (car romacs-loadup--error) '(no-such-condition))",
     'loadup::tests::failed_form_ends_its_file_but_not_the_drive', r'assert_eq!\(vars'),
    ('lisp dir not canonicalized before finding lisp-bundled', 'startup/runtime.rs',
     "    romacs_vm::host::canonicalize(dir).map_err(|e| format!(\"GNU lisp directory {}: {e}\", dir.display()))",
     "    Ok(dir.to_path_buf())",
     'startup::tests::runtime_tree::loadup_finds_bundled_lisp_through_a_symlinked_lisp_dir', r'assert_eq!\(found'),
    # vm2/loadpath: GNU's subdirs.el step (loadup.rs apply_subdirs) and its order.
    ('obsolete/ not moved last: script text differs', 'loadup.rs',
     '        let append = file == "obsolete";',
     '        let append = false;',
     'loadup::tests::update_subdirs_writes_what_gnus_script_writes', r'assert_eq!\(text\(&lisp\)\.map'),
    ('entries a subdirs.el added are not themselves visited', 'loadup.rs',
     '    let mut i = 0;\n    while i < load_path.len() {',
     '    let mut i = 0;\n    let n = load_path.len();\n    while i < n {',
     'loadup::tests::apply_subdirs_splices_as_gnus_startup_loop_does', r'assert_eq!\(path, gnu\)'),
    ('names outside the reproduced domain (~user, escapes, quotes, bytes, spaces) applied', 'loadup.rs',
     "    !name.is_empty() && name[0] != b'~' && name.iter().all(|&b| b.is_ascii_alphanumeric() || b\"-_.+,@=~\".contains(&b))",
     "    let _ = name; true",
     'loadup::tests::apply_subdirs_applies_nothing_outside_its_domain_and_says_so', r'a directory outside the domain reached'),
]

env = dict(__import__('os').environ)
fail = 0
for name, file, old, new, test, target in MUTANTS:
    path = root / SRC / file
    original = path.read_text()
    if original.count(old) != 1:
        print(f'NOT-APPLIED {name}: pattern count {original.count(old)}'); fail += 1; continue
    path.write_text(original.replace(old, new))
    try:
        assert path.read_text() != original
        p = subprocess.run(['cargo', 'test', '--locked', '-p', 'romacs-vm-gui', '--lib', test, '--', '--exact'],
                           cwd=root, capture_output=True, text=True, env=env)
        out = p.stdout + p.stderr
        compiled = 'test result' in out or 'panicked' in out
        failed = 'FAILED' in out or 'test result: FAILED' in out
        # the panic's source line must be the target assertion
        # Read the MUTATED source: a mutant that adds or removes lines moves them.
        lines = re.findall(r'panicked at (crates/romacs-vm-gui/src/[^:]+):(\d+)', out)
        at_target = False
        for f, n in lines:
            text = (root / f).read_text().splitlines()[int(n) - 1]
            if re.search(target, text): at_target = True
        status = 'KILLED' if compiled and failed and at_target else ('KILLED-ELSEWHERE' if failed else ('NO-COMPILE' if not compiled else 'SURVIVED'))
        fail += status != 'KILLED'
        first = next((l for l in out.splitlines() if 'panicked at' in l), '')
        print(f'{status:16s} {name}  [{test}]  {first.strip()[:160]}')
    finally:
        path.write_text(original)
        assert path.read_text() == original
print('RESULT', 'all killed at their target assertion' if not fail else f'{fail} not killed at target')
sys.exit(1 if fail else 0)
