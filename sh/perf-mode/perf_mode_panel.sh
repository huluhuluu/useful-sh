#!/system/bin/sh
# Called under perf_mode.sh's session lock. Only the display is controlled here.
set -eu
PATH=/system/bin
unset LD_LIBRARY_PATH LD_PRELOAD
dir=${PERF_MODE_STATE_DIR:?missing session directory}
saved=$dir/panel
jar=${0%/*}/perf_panel.jar

fail() {
    echo "perf_mode_panel: $*" >&2
    exit 1
}

[ "$(id -u)" = 2000 ] && [ ! -L "$dir" ] && [ "$(stat -c '%u:%a' "$dir")" = 2000:700 ] ||
    fail 'requires an adb shell and a private state directory'
boot=$(cat /proc/sys/kernel/random/boot_id)
locked() {
    dumpsys window policy | grep '^[[:space:]]*showing=true$' >/dev/null
}
asleep() {
    dumpsys power | grep -E 'mWakefulness=(Asleep|Dozing)$' >/dev/null
}
panel() {
    dumpsys SurfaceFlinger --displays | sed -n 's/^ *powerMode=//p'
}
awake() {
    power=$(dumpsys power)
    echo "$power" | grep -q 'mWakefulness=Awake$' &&
        echo "$power" | grep -q 'mStayOn=true$' && locked
}
active() {
    [ -f "$saved" ] && [ "$(cut -d' ' -f1 "$saved")" = "$boot" ] &&
        awake && [ "$(panel)" = Off ]
}
display() {
    CLASSPATH=$jar app_process / PanelPower "$1"
}

restore() {
    [ -f "$saved" ] || return 0
    read -r previous stay auto level < "$saved" || return 1
    failed=0
    if [ "$previous" = "$boot" ] && ! asleep; then
        if locked; then
            input keyevent KEYCODE_SLEEP || failed=1
            sleep 0.4
            asleep || failed=1
        elif [ "$(panel)" = Off ]; then
            # The owner unlocked during the session. Give the display back.
            display on || failed=1
        fi
    fi
    settings put global stay_on_while_plugged_in "$stay" || failed=1
    settings put system screen_brightness_mode "$auto" || failed=1
    settings put system screen_brightness "$level" || failed=1
    [ "$failed" = 0 ] && rm -f "$saved"
}

case ${1-} in
    status)
        if [ ! -e "$saved" ]; then echo off
        elif active; then echo on
        else fail 'session interrupted, run perf_mode.sh off'
        fi
        exit 0 ;;
    off) restore; exit $? ;;
    on) [ ! -e "$saved" ] || fail 'session exists' ;;
    *) exit 2 ;;
esac

asleep && locked || fail 'start with the phone asleep and locked'
dumpsys battery | grep -E '(USB|AC) powered: true' >/dev/null || fail 'USB or AC power required'
[ "$(panel)" = Off ] || fail 'expected a single powered-off panel'
display check || fail 'display API unavailable'
stay=$(settings get global stay_on_while_plugged_in)
auto=$(settings get system screen_brightness_mode)
level=$(settings get system screen_brightness)
case $stay:$auto:$level in *[!0-9:]*|:*|*::*|*:) fail 'unknown display settings' ;; esac

umask 077
echo "$boot $stay $auto $level" > "$saved.tmp"
mv "$saved.tmp" "$saved"
trap 'restore || echo "perf_mode_panel: retry perf_mode.sh off" >&2' EXIT
trap 'exit 1' INT HUP TERM
settings put system screen_brightness_mode 0
settings put system screen_brightness 2
settings put global stay_on_while_plugged_in "$((stay | 3))"
input keyevent KEYCODE_WAKEUP
for i in 1 2 3 4 5; do
    sleep 0.25
    if awake && [ "$(panel)" = On ]; then break; fi
done
awake && [ "$(panel)" = On ] || fail 'could not keep locked display awake'
display off
active || fail 'physical display did not power off'
trap - EXIT INT HUP TERM
