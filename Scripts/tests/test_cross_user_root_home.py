"""Test NSS fixture rewriting using text only; never modify local accounts."""
import importlib.util
import pathlib
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location(
    "root_home", pathlib.Path(__file__).resolve().parents[1] / "prepare-cross-user-root-home.py")
fixture = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fixture)


class RootHomeTests(unittest.TestCase):
    def test_only_root_home_changes(self):
        before = "daemon:x:1:1:daemon:/usr/sbin:/bin/false\nroot:x:0:0:root:/root:/bin/bash\n"
        expected = before.replace(":/root:", ":/tmp/p96.example/root:")
        self.assertEqual(fixture.root_home_snapshot(before, "/tmp/p96.example/root"), expected)

    def test_missing_duplicate_or_invalid_root_fails(self):
        for snapshot in ("", "root:x:0\n", "root:x:1:0:root:/root:/bin/sh\n",
                         "root:x:0:0::/:/bin/sh\nroot:x:0:0::/:/bin/sh\n"):
            with self.subTest(snapshot=snapshot), self.assertRaises(ValueError):
                fixture.root_home_snapshot(snapshot, "/tmp/p96.example/root")

    def test_invalid_home_fails(self):
        for home in ("relative", "/tmp/colon:home", "/tmp/new\nline", "/tmp/nul\0"):
            with self.subTest(home=home), self.assertRaises(ValueError):
                fixture.root_home_snapshot("root:x:0:0:root:/root:/bin/sh\n", home)

    def test_ineligible_environment_cannot_open_passwd(self):
        with patch.dict(fixture.os.environ, {}, clear=True), patch.object(fixture.os, "open") as opened:
            with self.assertRaises(SystemExit):
                fixture.main()
            opened.assert_not_called()


if __name__ == "__main__":
    unittest.main()
