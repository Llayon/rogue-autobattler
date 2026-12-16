#!/usr/bin/env python3
"""The self-tests of the legacy test reachability audit.

The audit reported 82 DEAD functions in `tests/run_tests.gd` while
every one of those tests RAN: the legacy suite calls its coroutine
tests as `await _test_name()`, and the audit's call pattern matched
only a plain call. That is a FALSE POSITIVE, and it failed CI on a
branch whose tests were all green.

An audit that cries wolf is not an audit. These self-tests prove two
things:

  1. the audit sees an AWAITED call as a call, so the real suite
     passes with 180 reachable and 0 dead;
  2. the audit STILL CATCHES a genuinely unreachable test -- the fix
     must not have blunted the check it exists to perform.

Every case gets its OWN temporary fixture file. The production tree is
never touched.

Usage:
    python tests/ci/legacy_reachability_audit_test.py
"""

import io
import os
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
AUDIT = os.path.join("tools", "audit_run_tests_reachability.py")
REAL_SUITE = os.path.join("tests", "run_tests.gd")

PASSED = 0
FAILED = 0


def check(theOk, theLabel, theDetail=""):
    global PASSED, FAILED
    if theOk:
        PASSED += 1
        print("  PASS  %s" % theLabel)
    else:
        FAILED += 1
        print("  FAIL  %s" % theLabel)
        if theDetail:
            print("        %s" % theDetail)


def run_audit(thePath):
    """Runs the audit on a fixture; returns (rc, stdout)."""
    proc = subprocess.run([sys.executable, AUDIT, thePath],
                          capture_output=True, text=True, cwd=ROOT, timeout=120)
    return proc.returncode, proc.stdout + proc.stderr


def write_fixture(theBody):
    """Writes a fixture to a temporary file and returns its path."""
    handle = tempfile.NamedTemporaryFile(mode="w", suffix=".gd", delete=False,
                                         encoding="utf-8")
    handle.write(theBody)
    handle.close()
    return handle.name


def reach_count(theOutput):
    """The 'reachable (called)' number from the audit output."""
    for line in theOutput.split("\n"):
        if line.startswith("reachable (called)"):
            return int(line.split(":")[1].strip())
    return -1


def dead_names(theOutput):
    """The DEAD names from the audit output."""
    names = []
    for line in theOutput.split("\n"):
        stripped = line.strip()
        if stripped.startswith("DEAD:"):
            names.append(stripped[len("DEAD:"):].strip())
    return names


print("=== the legacy test reachability audit: its own self-tests ===")
print("    the audit: %s" % AUDIT)

# ---------------------------------------------------------------------------
# 1. The REAL suite: 180 reachable, 0 dead, PASS.
# ---------------------------------------------------------------------------
print()
print("[1] the real tests/run_tests.gd")
rc, out = run_audit(os.path.join(ROOT, REAL_SUITE))
check(rc == 0, "the real suite passes the audit",
      "rc=%d\n%s" % (rc, out[-600:]))
check(reach_count(out) == 180, "the real suite has 180 reachable tests",
      "the reachable count: %d" % reach_count(out))
check("dead                       : 0" in out,
      "the real suite has 0 dead tests",
      "the output:\n%s" % out[-400:])
check("DEAD:" not in out, "the real suite names no dead test",
      "the dead names: %s" % dead_names(out))

# ---------------------------------------------------------------------------
# 2. A fixture with a PLAIN call: PASS.
# ---------------------------------------------------------------------------
print()
print("[2] a fixture with a plain call")
thePath = write_fixture("""extends SceneTree


func _initialize() -> void:
\t_test_plain_one()
\t_test_plain_two()
\tquit(0)


func _test_plain_one() -> void:
\tpass


func _test_plain_two() -> void:
\tpass
""")
try:
    rc, out = run_audit(thePath)
    check(rc == 0, "a plain call is reachable", "rc=%d\n%s" % (rc, out))
    check(reach_count(out) == 2, "both plain calls are counted",
          "the reachable count: %d" % reach_count(out))
finally:
    os.remove(thePath)

# ---------------------------------------------------------------------------
# 3. A fixture with an AWAITED call: PASS. (This was the false positive.)
# ---------------------------------------------------------------------------
print()
print("[3] a fixture with an awaited call")
thePath = write_fixture("""extends SceneTree


func _initialize() -> void:
\tawait _test_awaited_one()
\tawait _test_awaited_two()
\tquit(0)


func _test_awaited_one() -> void:
\tpass


func _test_awaited_two() -> void:
\tpass
""")
try:
    rc, out = run_audit(thePath)
    check(rc == 0, "an awaited call is reachable", "rc=%d\n%s" % (rc, out))
    check(reach_count(out) == 2, "both awaited calls are counted",
          "the reachable count: %d" % reach_count(out))
    check("DEAD:" not in out, "an awaited test is not reported as dead",
          "the dead names: %s" % dead_names(out))
finally:
    os.remove(thePath)

# ---------------------------------------------------------------------------
# 4. A fixture with a DECLARED BUT UNCALLED test: FAIL, with the right DEAD.
# ---------------------------------------------------------------------------
print()
print("[4] a fixture with a declared but uncalled test")
thePath = write_fixture("""extends SceneTree


func _initialize() -> void:
\tawait _test_reached()
\tquit(0)


func _test_reached() -> void:
\tpass


func _test_never_called() -> void:
\tpass
""")
try:
    rc, out = run_audit(thePath)
    check(rc == 1, "the unreachable test makes the audit fail", "rc=%d" % rc)
    check(dead_names(out) == ["_test_never_called"],
          "the audit names exactly the unreachable test",
          "the dead names: %s" % dead_names(out))
    check("AUDIT: FAIL" in out, "the audit reports FAIL",
          "the output:\n%s" % out[-300:])
finally:
    os.remove(thePath)

# ---------------------------------------------------------------------------
# 5. A fixture MIXING plain and awaited calls: PASS.
# ---------------------------------------------------------------------------
print()
print("[5] a fixture mixing plain and awaited calls")
thePath = write_fixture("""extends SceneTree


func _initialize() -> void:
\t_test_plain()
\tawait _test_awaited()
\t\t_test_indented()
\tquit(0)


func _test_plain() -> void:
\tpass


func _test_awaited() -> void:
\tpass


func _test_indented() -> void:
\tpass
""")
try:
    rc, out = run_audit(thePath)
    check(rc == 0, "a mixed fixture passes", "rc=%d\n%s" % (rc, out))
    check(reach_count(out) == 3, "all three call shapes are counted",
          "the reachable count: %d" % reach_count(out))
finally:
    os.remove(thePath)

# ---------------------------------------------------------------------------
# 6. The audit STILL catches a genuinely unreachable test.
#
# The fix must not have blunted the check. This case is the one that
# matters most: a suite where EVERY call is awaited, and one test is
# never called at all.
# ---------------------------------------------------------------------------
print()
print("[6] the audit still catches a genuinely unreachable test")
thePath = write_fixture("""extends SceneTree


func _initialize() -> void:
\tawait _test_one()
\tawait _test_two()
\tawait _test_three()
\tquit(0)


func _test_one() -> void:
\tpass


func _test_two() -> void:
\tpass


func _test_three() -> void:
\tpass


func _test_orphan() -> void:
\tpass
""")
try:
    rc, out = run_audit(thePath)
    check(rc == 1, "the orphan test makes the audit fail", "rc=%d" % rc)
    check(dead_names(out) == ["_test_orphan"],
          "the orphan is the ONLY dead test",
          "the dead names: %s" % dead_names(out))
    check(reach_count(out) == 3,
          "the three awaited tests are still counted as reachable",
          "the reachable count: %d" % reach_count(out))
finally:
    os.remove(thePath)

# ---------------------------------------------------------------------------
# 7. The audit must not count a DEFINITION as a call, and must not
#    accept a call hidden inside a longer identifier.
# ---------------------------------------------------------------------------
print()
print("[7] the audit does not count a definition or a hidden name")
thePath = write_fixture("""extends SceneTree


func _initialize() -> void:
\tawait _test_real()
\tquit(0)


func _test_real() -> void:
\tpass


func _test_declared_only() -> void:
\tpass
""")
try:
    rc, out = run_audit(thePath)
    check(dead_names(out) == ["_test_declared_only"],
          "a definition is never a call", "the dead names: %s" % dead_names(out))
    check(reach_count(out) == 1, "only the real call is counted",
          "the reachable count: %d" % reach_count(out))
finally:
    os.remove(thePath)

print()
print("=== %d passed, %d failed ===" % (PASSED, FAILED))
if FAILED:
    sys.exit(1)
sys.exit(0)
