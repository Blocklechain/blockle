"""Session teardown for the headless-Qt suite.

The Qt wallet UIs create a real QApplication + PySide6 QWidgets and an
``AgentLoop`` (asyncio loop on a daemon thread) across hundreds of tests. After the
whole suite PASSES, the CI headless-Qt runners intermittently segfault (exit 139)
during interpreter teardown — the crash is in the PySide6/Qt C++ object teardown +
daemon-thread GC race, not in any test. (The suite passes locally and the per-test
results are already reported by the time this runs.)

We first stop every AgentLoop cleanly, then — once pytest has finished and written
its results (hookwrapper: our post-yield code runs after all other sessionfinish
hooks, including the terminal summary) — flush and ``os._exit(exitstatus)`` to skip
the crash-prone CPython/Qt teardown. The REAL pass/fail code is propagated
verbatim, so a genuine test failure still fails the job; only the environmental
teardown crash is bypassed.
"""

import os
import sys

import pytest


def _stop_agent_loops():
    try:
        from blockle.qtmultichain import AgentLoop
    except Exception:
        return
    try:
        AgentLoop.stop_all()
    except Exception:
        pass


# Failed reports, kept so the traceback survives the os._exit below.
#
# WHY THIS EXISTS. The docstring above claims the post-yield code runs after
# pytest's terminal summary. In practice it does not: pytest's own terminal
# reporter is ALSO a sessionfinish hookwrapper, and the relative order of two
# wrappers is not guaranteed, so os._exit can fire before the FAILURES section
# is written. The observable result in CI is a run that says
#
#     tests/test_wallet_export.py::test_...never_touches_network FAILED [ 95%]
#     [conftest] sessionfinish: collected=865 failed=1 exitstatus=1
#
# and NOTHING about which assertion failed or why.
#
# That is worst exactly where it hurts most. The test that keeps catching this
# is the one asserting a wallet export neither prints a secret nor touches the
# network — it fails intermittently on the macOS runner and passes on a rerun
# and locally, so the traceback is the only evidence there is, and it was being
# thrown away every time. A flaky security test nobody can diagnose is a test
# that gets ignored, which is the same as not having it.
_FAILED_REPORTS = []


def pytest_runtest_logreport(report):
    if report.failed:
        _FAILED_REPORTS.append(report)


@pytest.hookimpl(hookwrapper=True)
def pytest_sessionfinish(session, exitstatus):
    # Let every other sessionfinish hook run first (so pytest's own summary prints).
    yield
    _stop_agent_loops()
    # os._exit can cut pytest's summary, so emit the result AND every failure
    # ourselves rather than trusting hook ordering with it.
    try:
        collected = getattr(session, "testscollected", "?")
        failed = getattr(session, "testsfailed", "?")
        print("\n[conftest] sessionfinish: collected=%s failed=%s exitstatus=%s "
              "-> os._exit (bypassing Qt teardown)" % (collected, failed, int(exitstatus)))
    except Exception:
        pass
    try:
        if _FAILED_REPORTS:
            print("\n[conftest] ==== FAILURES (printed here because os._exit "
                  "may cut pytest's own summary) ====")
            for rep in _FAILED_REPORTS:
                print("\n[conftest] FAILED %s (%s)" % (rep.nodeid, rep.when))
                print(str(rep.longrepr))
                # Captured output often carries the real cause (an unexpected
                # network call, a leaked value) that the assertion only hints at.
                for name, content in getattr(rep, "sections", []):
                    if content.strip():
                        print("[conftest] --- %s ---\n%s" % (name, content))
    except Exception as e:
        print("[conftest] could not print failure detail: %r" % (e,))
    try:
        sys.stdout.flush()
        sys.stderr.flush()
    except Exception:
        pass
    # Exit immediately with the real status, bypassing the segfault-prone Qt/CPython
    # interpreter teardown. int() because exitstatus may be a pytest.ExitCode enum.
    os._exit(int(exitstatus))
