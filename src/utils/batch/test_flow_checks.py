"""Tests for flow_checks.py: what the console may put on a command line, and how script output is read.

Run: python3 -m unittest src/utils/batch/test_flow_checks.py   (needs no cluster)
"""

import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import subprocess  # noqa: E402

import flow_checks as fc  # noqa: E402
from flow_checks import ALL, BY_KEY, CHECKS, argv_for, check_items, lines_of, spawn, stop  # noqa: E402


class ArgvTest(unittest.TestCase):
    def test_defaults_are_used_when_nothing_is_sent(self):
        argv = argv_for(BY_KEY["payment-interop"])
        self.assertEqual(argv[-2:], ["-a", "3"])

    def test_a_chosen_value_is_passed(self):
        argv = argv_for(ALL["make-payment"], {"payer": "redbank", "payee": "redbank", "amount": "7"})
        self.assertEqual(argv[-6:], ["-t", "redbank", "-d", "redbank", "-a", "7"])

    def test_values_outside_the_choices_or_pattern_are_refused(self):
        for values in ({"payer": "evilbank"}, {"amount": "5; rm -rf /"}, {"amount": "500"}, {"amount": "-1"},
                       {"amount": "3\n"}):
            with self.subTest(values=values), self.assertRaises(ValueError):
                argv_for(ALL["make-payment"], values)

    def test_a_batch_file_must_be_one_of_gazelles(self):
        with self.assertRaises(ValueError):
            argv_for(ALL["submit-batch"], {"csv": "../../../../etc/passwd"})

    def test_a_flag_is_added_only_when_ticked(self):
        self.assertNotIn("-g", argv_for(ALL["submit-batch"], {"govstack": False}))
        self.assertIn("-g", argv_for(ALL["submit-batch"], {"govstack": True}))

    def test_every_script_named_exists(self):
        for c in ALL.values():
            script = next(a for a in c.argv if a.endswith((".py", ".sh")))
            self.assertTrue(os.path.exists(script), script)

    def test_the_e2e_suite_is_left_out_of_a_full_run_by_default(self):
        self.assertEqual([c.key for c in CHECKS if c.optional], ["e2e"])


class CheckItemsTest(unittest.TestCase):
    def test_ticks_crosses_and_question_marks(self):
        lines = ["  ✓ first check\n", "\x1b[31m  ✗ second (got 4)\x1b[0m\n", "  ? third\n", "plain text\n"]
        self.assertEqual(check_items(lines), [(True, "first check"), (False, "second (got 4)"), (None, "third")])

    def test_unindented_info_lines_are_not_checks(self):
        lines = ["✓ Signature generated\n", "✓ Auto-detected payer MSISDN: 0413356886\n", "  ✓ Payer debit\n"]
        self.assertEqual(check_items(lines), [(True, "Payer debit")])

    def test_verify_endpoints_lines(self):
        lines = ["  [PASS] PHEE Channel                     HTTP 404\n", "  [FAIL] Kibana     HTTP 000\n",
                 "  [WARN] Mongo Express    HTTP 503\n"]
        self.assertEqual(check_items(lines), [(True, "PHEE Channel HTTP 404"), (False, "Kibana HTTP 000"),
                                              (None, "Mongo Express HTTP 503")])


class ProcessTest(unittest.TestCase):
    def test_progress_redraws_and_bad_bytes(self):
        proc = spawn(["bash", "-c", r"printf 'wait 1s\rwait 2s\rdone\n\xff ok\n'"])
        self.assertEqual(list(lines_of(proc)), ["done", "\ufffd ok"])
        self.assertEqual(proc.wait(), 0)

    def test_python_output_arrives_before_the_script_ends(self):
        proc = spawn(["python3", "-c", "import time; print('first'); time.sleep(30)"])
        try:
            self.assertEqual(next(lines_of(proc)), "first")
        finally:
            stop(proc)
        self.assertNotEqual(proc.wait(timeout=10), 0)

    def test_stop_ends_what_the_script_started(self):
        proc = spawn(["bash", "-c", "sleep 300 & echo $!; wait"])
        child = int(next(lines_of(proc)))
        stop(proc)
        proc.wait(timeout=10)
        alive = subprocess.run(["kill", "-0", str(child)], capture_output=True).returncode == 0
        self.assertFalse(alive, "the script's child survived stop()")



class InstalledTest(unittest.TestCase):
    """A check whose script isn't in this Gazelle (it comes with a later change) is skipped, not failed."""

    def test_every_shipped_check_names_a_script(self):
        for c in fc.CHECKS:
            self.assertTrue(c.argv[1].endswith((".py", ".sh")), c.key)

    def test_a_missing_script_is_not_installed(self):
        c = fc.Check("x", "X", "proves", [fc.PYTHON, os.path.join(fc.UTILS, "batch", "no-such-check.py")], 1)
        self.assertFalse(fc.installed(c))

    def test_this_runner_is_installed(self):
        c = fc.Check("x", "X", "proves", [fc.PYTHON, os.path.join(fc.UTILS, "batch", "verify-payment-flows.py")], 1)
        self.assertTrue(fc.installed(c))


if __name__ == "__main__":
    unittest.main()
