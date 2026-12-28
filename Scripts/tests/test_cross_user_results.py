"""The acceptance gate must reject skipped or incomplete serial XCTest evidence."""
import importlib.util
import pathlib
import unittest

spec = importlib.util.spec_from_file_location(
    "cross_user_results", pathlib.Path(__file__).resolve().parents[1] / "check-cross-user-results.py")
gate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gate)


class CrossUserResultsTests(unittest.TestCase):
    def event(self, name, status):
        return f"Test Case 'PostDaemonCrossUserTests.{name}' {status} (0.123 seconds).\n"

    def report(self):
        return "".join(self.event(name, status) for name in sorted(gate.EXPECTED)
                       for status in ("started", "passed"))

    def test_all_six_pass(self):
        self.assertEqual(len(gate.check_results(self.report())), 6)
        qualified = self.report().replace("'PostDaemonCrossUserTests", "'PostCLITests.PostDaemonCrossUserTests")
        self.assertEqual(len(gate.check_results(qualified)), 6)

    def test_missing_duplicate_unexpected_and_wrong_suite(self):
        name = sorted(gate.EXPECTED)[0]
        reports = ["", self.report().replace(self.event(name, "passed"), ""),
                   self.report() + self.event(name, "passed"),
                   self.report() + self.event("testOther", "passed"),
                   self.report().replace("PostDaemonCrossUserTests", "OtherTests")]
        for report in reports:
            with self.subTest(report=report):
                with self.assertRaises(ValueError):
                    gate.check_results(report)

    def test_every_case_must_pass(self):
        for name in gate.EXPECTED:
            for status in ("skipped", "failed"):
                with self.subTest(name=name, status=status):
                    report = self.report().replace(self.event(name, "passed"), self.event(name, status))
                    with self.assertRaises(ValueError):
                        gate.check_results(report)

    def test_skip_is_rejected_even_with_a_pass(self):
        with self.assertRaises(ValueError):
            gate.check_results(self.report() + self.event(sorted(gate.EXPECTED)[0], "skipped"))


if __name__ == "__main__":
    unittest.main()
