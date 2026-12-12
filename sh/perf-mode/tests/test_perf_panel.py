"""Exercise the panel controller without a display or privileged Android calls."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


BENCH = Path(__file__).resolve().parents[1]


@unittest.skipUnless(sys.platform == "linux" and shutil.which("flock"), "requires Linux and flock")
class PanelTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.env = dict(os.environ, PERF_MODE_CTL="", PERF_MODE_STATE_DIR=str(self.root / "state"))
        self.shell = os.environ.get("TEST_SHELL", "sh")
        shutil.copy(BENCH / "perf_mode.sh", self.root)
        ctl = (BENCH / "perf_mode_panel.sh").read_text()
        # Substitute only Android commands and the user identity in the controller.
        mock = r"""
id() { echo 2000; }
stat() { echo 2000:700; }
sleep() { :; }
dumpsys() {
    case $1 in
        power) echo "mWakefulness=$(cat wake)"; echo mStayOn=true ;;
        window) echo showing=true ;;
        battery) echo "$(cat power_src)" ;;
        SurfaceFlinger) echo "powerMode=$(cat display)" ;;
    esac
}
input() {
    case $2 in
        KEYCODE_WAKEUP) echo Awake >wake; echo On >display ;;
        KEYCODE_SLEEP) echo Asleep >wake; echo Off >display ;;
    esac
}
settings() {
    if [ "$1" = get ]; then cat "$3"; else echo "$4" >"$3"; fi
}
app_process() {
    case $3 in
        off) [ -f reject ] || echo Off >display ;;
        on) echo On >display ;;
    esac
}
"""
        controller = self.root / "perf_mode_panel.sh"
        controller.write_text(ctl.replace("#!/system/bin/sh", "#!/bin/" + self.shell)
                              .replace("PATH=/system/bin", mock))
        controller.chmod(0o700)
        self.original = {"wake": "Asleep", "display": "Off", "screen_brightness_mode": "1",
                         "stay_on_while_plugged_in": "1", "screen_brightness": "37",
                         "power_src": "USB powered: true"}
        for key, val in self.original.items():
            (self.root / key).write_text(val)

    def invoke(self, *args, code=0):
        result = subprocess.run([self.shell, "perf_mode.sh", *args], cwd=self.root, env=self.env,
                                capture_output=True, text=True, timeout=8)
        self.assertEqual(result.returncode, code, result.stderr)
        return result.stdout

    def assert_restored(self):
        for key, val in self.original.items():
            self.assertEqual((self.root / key).read_text().strip(), val)
        self.assertEqual(self.invoke("status"), "off\n")

    def test_command_and_failure(self):
        self.assertEqual(self.invoke("sh", "-c", 'echo "$(cat wake) $(cat display)"; exit 23',
                                     code=23), "Awake Off\n")
        self.assert_restored()
        (self.root / "reject").touch()
        self.invoke("touch", "launched", code=125)
        self.assertFalse((self.root / "launched").exists())
        self.assert_restored()

    def test_manual_session_and_external_sleep(self):
        self.invoke("on")
        self.assertEqual(self.invoke("status"), "on\n")
        self.invoke("true")
        self.assertEqual(self.invoke("status"), "on\n")
        (self.root / "wake").write_text("Asleep")
        self.invoke("status", code=125)
        self.invoke("off")
        self.assert_restored()

    def test_ac_power_supported_and_unpowered_rejected(self):
        (self.root / "power_src").write_text("AC powered: true")
        self.assertEqual(self.invoke("sh", "-c", 'cat stay_on_while_plugged_in'), "3\n")
        (self.root / "power_src").write_text("USB powered: true")
        self.assert_restored()
        (self.root / "power_src").write_text("USB powered: false\nAC powered: false")
        self.invoke("true", code=125)
        (self.root / "power_src").write_text("USB powered: true")
        self.assert_restored()
