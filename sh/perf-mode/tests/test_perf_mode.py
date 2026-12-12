"""Exercise the command wrapper with an isolated policy, never a phone."""
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import unittest


WRAPPER = Path(__file__).resolve().parents[1] / "perf_mode.sh"


@unittest.skipUnless(os.name == "posix" and shutil.which("flock"), "requires sh and flock")
class PerfModeTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.mode = self.root / "mode"
        self.mode.write_text("off\n")
        self.events = self.root / "events"
        self.events.touch()
        ctl = self.root / "control"
        ctl.write_text("""#!/bin/sh
case $1 in
    status) cat mode ;;
    on|off)
        echo "$1" >> events
        [ "$FAIL" != "$1" ] || exit 1
        echo "$1" > mode ;;
    *) exit 2 ;;
esac
""")
        ctl.chmod(0o700)
        self.env = dict(os.environ, PERF_MODE_CTL=str(ctl),
                        PERF_MODE_STATE_DIR=str(self.root / "session"), FAIL="")
        self.command = [os.environ.get("TEST_SHELL", "sh"), str(WRAPPER)]

    def invoke(self, *args, data=b"", check=True):
        return subprocess.run(self.command + list(args), env=self.env, cwd=self.root,
                              capture_output=True, input=data, timeout=8, check=check)

    def test_passes_argv_input_environment_cwd_and_exit_code(self):
        tool = self.root / "my tool"
        tool.write_text("""#!/bin/sh
[ "$(cat mode)" = on ] || exit 55
printf '<%s>' "$@" "$SAMPLE"
cat
echo diagnostic >&2
exit 37
""")
        tool.chmod(0o700)
        self.env["PATH"] = str(self.root) + os.pathsep + self.env["PATH"]
        self.env["SAMPLE"] = "a b"
        args = ["", "x y", "*", "'q'", "$HOME", ";touch injected", "$(touch injected)", "--"]
        p = self.invoke("my tool", *args, data=b"input\x00\n", check=False)
        self.assertEqual(p.returncode, 37)
        self.assertEqual(p.stdout, "".join(f"<{a}>" for a in args + ["a b"]).encode() + b"input\x00\n")
        self.assertEqual(p.stderr, b"diagnostic\n")
        self.assertFalse((self.root / "injected").exists())
        self.assertEqual(self.events.read_text(), "on\noff\n")

    def test_preserves_preexisting_policy_and_escapes_reserved_words(self):
        self.mode.write_text("on\n")
        self.env["PATH"] = str(self.root) + os.pathsep + self.env["PATH"]
        tool = self.root / "off"
        tool.write_text("#!/bin/sh\necho command\n")
        tool.chmod(0o700)
        self.assertEqual(self.invoke("--", "off").stdout, b"command\n")
        self.assertEqual(self.invoke("status").stdout, b"on\n")
        self.assertEqual(self.events.read_text(), "")
        self.invoke("off")
        self.invoke("on")
        self.invoke("on")
        self.invoke("/bin/true")
        self.invoke("off")
        self.assertEqual(self.events.read_text(), "off\non\noff\n")

    def test_errors(self):
        self.assertEqual(self.invoke("--", check=False).returncode, 2)
        self.env["FAIL"] = "on"
        self.assertEqual(self.invoke("touch", "launched", check=False).returncode, 125)
        self.assertFalse((self.root / "launched").exists())
        self.env["FAIL"] = ""
        self.assertEqual(self.invoke("./missing", check=False).returncode, 127)
        self.assertEqual(self.mode.read_text(), "off\n")
        self.env["FAIL"] = "off"
        p = self.invoke("sh", "-c", "exit 23", check=False)
        self.assertEqual(p.returncode, 23)
        self.assertIn(b"restore failed", p.stderr)

    def hold(self):
        p = subprocess.Popen(self.command + [sys.executable, "-c",
                             "print('ready', flush=True); input()"],
                             env=self.env, cwd=self.root, stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        self.addCleanup(p.communicate, b"\n", timeout=5)
        self.assertEqual(p.stdout.readline(), b"ready\n")
        return p

    def test_overlap_and_signal(self):
        a, b = self.hold(), self.hold()
        self.assertEqual(self.invoke("off", check=False).returncode, 125)
        a.stdin.write(b"\n")
        a.stdin.flush()
        self.assertEqual(a.wait(5), 0)
        self.assertEqual(self.events.read_text(), "on\n")
        b.send_signal(signal.SIGTERM)
        self.assertEqual(b.wait(5), 143)
        self.assertEqual(self.events.read_text(), "on\noff\n")

    def test_manual_on_takes_over(self):
        p = self.hold()
        self.invoke("on")
        p.stdin.write(b"\n")
        p.stdin.flush()
        self.assertEqual(p.wait(5), 0)
        self.assertEqual(self.events.read_text(), "on\n")
        self.invoke("off")
        self.assertEqual(self.mode.read_text(), "off\n")

    def test_standalone_help_needs_no_controller_or_state(self):
        isolated = self.root / "isolated"
        isolated.mkdir()
        shutil.copy(WRAPPER, isolated / "perf_mode.sh")
        env = dict(self.env, PERF_MODE_CTL="")
        p = subprocess.run([os.environ.get("TEST_SHELL", "sh"), str(isolated / "perf_mode.sh"), "--help"],
                           env=env, cwd=isolated, capture_output=True, timeout=8, check=False)
        self.assertEqual(p.returncode, 0)
        self.assertIn(b"on|off|status", p.stdout)
        self.assertFalse(Path(env["PERF_MODE_STATE_DIR"]).exists())


if __name__ == "__main__":
    unittest.main()
