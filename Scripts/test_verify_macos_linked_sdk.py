import unittest

from verify_macos_linked_sdk import check


class LinkedSDKTests(unittest.TestCase):
    def test_deployment_target_remains_independent_of_linked_sdk(self):
        sample = "Load command 8\n  cmd LC_BUILD_VERSION\n  platform MACOS\n  minos 14.0\n  sdk 27.2\n"
        check(sample, "27.2.0")
        for invalid in (sample.replace("sdk 27.2", "sdk 14.0"), sample.replace("MACOS", "IOS"),
                        sample.replace("sdk 27.2", "sdk n/a"), sample.replace("minos 14.0", "minos 27.2"),
                        sample.replace("minos 14.0", ""), sample + "  sdk 27.2\n", sample + sample, ""):
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                check(invalid, "27.2")


if __name__ == "__main__":
    unittest.main()
