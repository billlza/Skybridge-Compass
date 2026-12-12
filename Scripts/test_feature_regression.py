import copy
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import check_feature_regression as gate


def receipt():
    return {"schema": 1, "complete": True, "environment": {"xcode": "same"},
            "sourceBefore": "a", "sourceAfter": "a",
            "commands": dict.fromkeys(gate.CHECKS, 0),
            "cases": {kind: {"first": "passed", "second": "skipped"} for kind in gate.MANDATORY}}


class FeatureRegressionTests(unittest.TestCase):
    def test_isolated_runner_only_deletes_its_created_simulator_even_on_failure(self):
        owned = "c3fcc6bf-3dd1-4da0-90ec-02f2deeeb083"
        with patch.object(gate, "output", side_effect=[owned, owned]) as calls, patch.object(gate.subprocess, "run") as clean:
            with self.assertRaisesRegex(RuntimeError, "native runner failed"):
                with gate.fresh_simulator(["runtime", "model"], Path.cwd()) as actual:
                    self.assertEqual(actual, owned)
                    raise RuntimeError("native runner failed")
            self.assertEqual(calls.call_args_list[0].args[0][-2:], ["model", "runtime"])
            clean.assert_called_once_with(["xcrun", "simctl", "delete", owned], cwd=Path.cwd(), check=True)

    def test_empty_failed_missing_and_changing_inputs_are_rejected(self):
        for field, value in (("complete", False), ("sourceAfter", "b"), ("commands", {}),
                             ("commands", {**dict.fromkeys(gate.CHECKS, 0), "mac-tests": 1}),
                             ("cases", {kind: {} for kind in gate.MANDATORY})):
            with self.subTest(field=field), self.assertRaises(gate.GateError):
                gate.passing({**receipt(), field: value})

    def test_removal_new_skip_and_runtime_change_block_candidate(self):
        base = receipt()
        for change in ("removed", "skipped", "environment"):
            with self.subTest(change=change), self.assertRaises(gate.GateError):
                after = copy.deepcopy(base)
                if change == "environment":
                    after["environment"] = {}
                elif change == "removed":
                    del after["cases"]["ios"]["second"]
                else:
                    after["cases"]["ios"]["first"] = "skipped"
                gate.compare(base, after)
        after = copy.deepcopy(base)
        after["cases"]["ios"]["new"] = "passed"
        gate.compare(base, after)

    def test_case_results_are_unique_and_identified(self):
        node = {"nodeType": "Test Case", "nodeIdentifierURL": "test://project/tests/file", "result": "Passed"}
        tree = {"testNodes": [{"children": [node]}]}
        self.assertEqual(gate.ios_cases(tree), {node["nodeIdentifierURL"]: "passed"})
        for bad in ([node, node], [dict(node, result="Unknown")], [], [dict(node, nodeIdentifierURL="")]):
            with self.subTest(nodes=bad), self.assertRaises(gate.GateError):
                gate.ios_cases({"testNodes": bad})

    def test_mac_requires_both_test_frameworks_and_complete_counts(self):
        with tempfile.TemporaryDirectory() as directory:
            xml = Path(directory) / "swift.xml"
            xml.write_text('<testsuites><testsuite tests="1"><testcase classname="Suite" name="case()"/>'
                           '</testsuite></testsuites>')
            log = ("Test Case '-[Module.Suite testPin]' passed (0.04 seconds).\n"
                   "Test Suite 'All tests' passed at some-time.\nExecuted 1 test, with 0 failures")
            self.assertEqual(gate.mac_cases(log, xml)["mac-swift-testing"], {"Suite/case()": "passed"})
            with self.assertRaises(gate.GateError):
                gate.mac_cases(log.replace("Executed 1 test", "Executed 2 tests"), xml)
            xml.write_text('<testsuites><testsuite tests="0"/></testsuites>')
            with self.assertRaises(gate.GateError):
                gate.mac_cases(log, xml)


if __name__ == "__main__":
    unittest.main()
