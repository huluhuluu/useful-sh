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
        ctl = (BENCH / "perf_mode.sh").read_text()
        # Substitute only Android commands and the user identity in the controller.
        mock = r"""
id() { echo 2000; }
sleep() { :; }
mktemp() {
    # Toybox rejects a filename suffix after the placeholder.
    case "$2" in *XXX) command mktemp "$@" ;; *) return 1 ;; esac
}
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
    if [ "$1 $3 $4" = "put screen_brightness 2" ] && [ -f refuse ]; then return 1; fi
    if [ "$1" = get ]; then cat "$3"; else echo "$4" >"$3"; fi
}
app_process() {
    [ "$(stat -c %a "$CLASSPATH")" = 400 ] || return 1
    [ "$(sha256sum "$CLASSPATH" | cut -d' ' -f1)" = f54af75ace27e298651d6c7d1253f1f75bfb2f49ec58393db008935e98ef9524 ] || return 1
    case $3 in
        off) [ -f reject ] || echo Off >display ;;
        on) echo On >display ;;
    esac
}
"""
        (self.root / "perf_mode.sh").write_text(ctl.replace("PATH=/system/bin", mock))
        self.original = {"wake": "Asleep", "display": "Off", "screen_brightness_mode": "1",
                         "stay_on_while_plugged_in": "1", "screen_brightness": "37",
                         "power_src": "USB powered: true"}
        for key, val in self.original.items():
            (self.root / key).write_text(val)

    def invoke(self, *args, code=0):
        result = subprocess.run([self.shell, "perf_mode.sh", *args], cwd=self.root, env=self.env,
                                capture_output=True, text=True, timeout=8)
        self.assertEqual(result.returncode, code, result.stderr)
        self.assertFalse(list((self.root / "state").glob("PanelPower.*")))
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

    def test_standalone_self_check(self):
        self.assertEqual(self.invoke(self.shell, "perf_mode.sh", "status"), "on\n")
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

    def test_setup_failure_rolls_back_without_running_command(self):
        (self.root / "refuse").touch()
        self.invoke("touch", "launched", code=125)
        self.assertFalse((self.root / "launched").exists())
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
