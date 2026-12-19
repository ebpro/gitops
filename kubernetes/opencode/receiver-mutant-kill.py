#!/usr/bin/env python3
"""Mutant-kill harness for the OPS-41 T1 race regression test (OPS-47).

Non-vacuity proof of the F1 regression protection: T1
(``test_t1_concurrent_same_ticket_creates_single_worktree``) must FAIL when
the per-session dispatch lock ``_dispatch_lock`` (receiver/app.py) is
neutralised. Neutralisation is IN MEMORY ONLY -- the tests module is
exec'd, then ``rt.app._dispatch_lock`` is monkeypatched to
``contextlib.nullcontext``. No file on disk is ever modified.

Usage (one mode per process invocation; no argument orchestrates both):

    receiver-mutant-kill.py            # control + mutant, each in its own process
    receiver-mutant-kill.py control    # real lock: T1 must PASS  -> CONTROL-OK
    receiver-mutant-kill.py mutant     # nullcontext lock: T1 must FAIL -> MUTANT-DETECTED

Exit codes: 0 = the phase verdict matches expectations (control passes,
mutant is killed), or -- in ``all`` mode -- both phases matched (HARNESS-OK).
1 = UNEXPECTED: the mutant survived (the F1 regression protection is lost),
or the control phase failed (a real F1 regression in the tree), or a bad mode.

Stdlib only, offline (no network, no sockets), python 3.12 compatible,
works from any cwd (paths resolved from __file__, mirroring receiver-tests.py).
"""
import contextlib
import importlib.util
import io
import os
import subprocess
import sys
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
TESTS = os.path.join(HERE, "receiver-tests.py")
T1 = "test_t1_concurrent_same_ticket_creates_single_worktree"


def _load_tests_module():
    """Exec receiver-tests.py as a module (it loads app.py the same way)."""
    spec = importlib.util.spec_from_file_location("rt", TESTS)
    rt = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(rt)
    return rt


def run_phase(mode):
    """Run T1 once in-process; return True iff the verdict is as expected."""
    rt = _load_tests_module()
    if mode == "mutant":
        # MUTATION (in-memory only): simulate the F1 lock removal.
        rt.app._dispatch_lock = lambda sid: contextlib.nullcontext()
    t = rt.Ops41RegressionTests(T1)
    res = unittest.TextTestRunner(stream=io.StringIO(), verbosity=0).run(
        unittest.TestSuite([t]))
    bad = len(res.failures) + len(res.errors)
    print(f"[{mode}] failures+errors={bad}")
    for _, tb in res.failures + res.errors:
        print(tb.strip().splitlines()[-1])
    ok = (bad == 0) if mode == "control" else (bad > 0)
    print("CONTROL-OK" if (mode == "control" and ok) else
          ("MUTANT-DETECTED" if (mode == "mutant" and ok) else "UNEXPECTED"))
    return ok


def run_all():
    """Orchestrate both phases, each isolated in its own subprocess."""
    ok = True
    for mode in ("control", "mutant"):
        print(f"=== phase {mode} ===")
        proc = subprocess.run(
            [sys.executable, os.path.abspath(__file__), mode],
            capture_output=True, text=True)
        sys.stdout.write(proc.stdout)
        if proc.stderr:
            sys.stderr.write(proc.stderr)
        phase_ok = proc.returncode == 0
        print(f"[{mode}] exit={proc.returncode} -> "
              f"{'OK' if phase_ok else 'FAILED'}")
        ok = ok and phase_ok
    print("HARNESS-OK" if ok else "HARNESS-FAILED")
    return ok


def main():
    mode = sys.argv[1] if len(sys.argv) > 1 else "all"
    if mode not in ("control", "mutant", "all"):
        print(f"UNEXPECTED: unknown mode {mode!r} "
              "(usage: receiver-mutant-kill.py [control|mutant])")
        return 1
    if mode == "all":
        return 0 if run_all() else 1
    return 0 if run_phase(mode) else 1


if __name__ == "__main__":
    sys.exit(main())