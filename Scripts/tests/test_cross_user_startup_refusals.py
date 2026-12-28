"""Startup negatives must prove their refusal, without running the privileged fixture."""
import ast
import importlib.util
import pathlib
import signal
import tempfile
import types
import unittest
from unittest import mock

spec = importlib.util.spec_from_file_location(
    "cross_user", pathlib.Path(__file__).resolve().parents[1] / "test-cross-user.py")
fixture = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fixture)


class StartupRefusalTests(unittest.TestCase):
    path = pathlib.Path("/fixture/runtime/socket/nested")
    message = "adminGroup 20960 cannot traverse this directory"

    def refusal(self, path=None):
        return f"Error: Could not inspect {path or self.path}: {self.message}.\n"

    def check(self, output, returncode=1):
        return fixture.check_startup_refusal("0700 directory", returncode, output, self.message, self.path)

    def test_expected_refusal(self):
        self.assertEqual(self.check("starting\n" + self.refusal()), [self.refusal().strip()])
        self.assertEqual(fixture.check_startup_refusal(
            "blank adminGroup", 1, 'Error: " " is not a group on this system.\n',
            "is not a group on this system"), ['Error: " " is not a group on this system.'])

    def test_wrong_reason_wrong_path_signal_success_and_empty_log(self):
        for output, code in [("Error: unrelated setup failure\n", 1),
                             (self.refusal(self.path.parent), 1),
                             (self.refusal(str(self.path) + "/child"), 1),
                             (self.refusal(self.path.parent) + f"path={self.path}: elsewhere\n", 1),
                             (self.refusal(), -signal.SIGSEGV), (self.refusal(), 0),
                             ("", 1), ("\n ", 1)]:
            with self.subTest(output=output, code=code):
                with self.assertRaises(RuntimeError) as error:
                    self.check(output, code)
                self.assertIn("0700 directory", str(error.exception))
                self.assertIn(f"exit={code}", str(error.exception))
                self.assertIn(output if output.strip() else "<empty>", str(error.exception))

    def test_start_uses_only_its_own_exited_process_log(self):
        # Exercise the actual nested start() without main()'s privileged setup.
        tree = ast.parse(pathlib.Path(spec.origin).read_text())
        main = next(node for node in tree.body if isinstance(node, ast.FunctionDef) and node.name == "main")
        start = next(node for node in main.body if isinstance(node, ast.FunctionDef) and node.name == "start")
        with tempfile.TemporaryDirectory() as directory:
            runtime = pathlib.Path(directory)
            (runtime / "daemon-0.log").write_text(self.refusal())
            namespace = dict(vars(fixture), runtime=runtime, processes=[object()], service=1, admin=2,
                             binary="unused", identity=lambda *args: [], environment=lambda uid: {},
                             endpoint=runtime / "absent")
            exec(compile(ast.Module(body=[start], type_ignores=[]), spec.origin, "exec"), namespace)
            for output, code, accepted in [("unrelated error\n", 1, False),
                                            (self.refusal(), -signal.SIGSEGV, False),
                                            ("", 1, False), (self.refusal(), 1, True)]:
                with self.subTest(output=output, code=code):
                    namespace["processes"] = [object()]

                    def launch(*args, **kwargs):
                        kwargs["stderr"].write(output.encode())
                        return types.SimpleNamespace(returncode=code, poll=lambda: code)

                    with mock.patch.object(fixture.subprocess, "Popen", side_effect=launch), \
                            mock.patch.object(fixture.pwd, "getpwuid", return_value=types.SimpleNamespace(pw_gid=1)), \
                            mock.patch("builtins.print"):
                        if accepted:
                            namespace["start"](refusal=("0700 directory", self.message, self.path))
                        else:
                            with self.assertRaises(RuntimeError):
                                namespace["start"](refusal=("0700 directory", self.message, self.path))


if __name__ == "__main__":
    unittest.main()
