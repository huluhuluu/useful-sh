#!/system/bin/sh
# Hold the selected performance policy for one foreground command or a manual session.
# Runs entirely as the caller (normal adb shell, no su).
usage() {
    echo 'usage: perf_mode.sh on|off|status'
    echo '       perf_mode.sh [--] COMMAND [ARG ...]'
    echo 'Start locked and asleep on USB or AC power. A foreground command restores the previous mode.'
}

case ${1-} in
    -h|--help) usage; exit 0 ;;
    on|off|status) action=$1; shift; [ "$#" -eq 0 ] || { usage >&2; exit 2; } ;;
    *) action=run
       if [ "${1-}" = -- ]; then shift; fi
       [ "$#" -gt 0 ] || { usage >&2; exit 2; } ;;
esac

# Keep the Android tools and their environment separate from the user's command.
panel_control() (
    PATH=/system/bin
    unset LD_LIBRARY_PATH LD_PRELOAD
    umask 077
    saved=$state/panel
    [ "$(id -u)" = 2000 ] || fail 'requires adb shell'
    boot=$(cat /proc/sys/kernel/random/boot_id) || fail 'cannot read boot ID'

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
        power=$(dumpsys power) || return 1
        echo "$power" | grep -q 'mWakefulness=Awake$' &&
            echo "$power" | grep -q 'mStayOn=true$' && locked
    }
    active() {
        [ -f "$saved" ] && [ "$(cut -d' ' -f1 "$saved")" = "$boot" ] &&
            awake && [ "$(panel)" = Off ]
    }
    display() (
        # Android mktemp requires the Xs at the end of the template.
        tmp=$(mktemp -d "$state/PanelPower.XXXXXXXX") || exit 1
        jar=$tmp/control.jar
        trap 'rm -f "$jar"; rmdir "$tmp"' EXIT
        trap 'exit 1' INT HUP TERM
        panel_jar >"$jar" && chmod 400 "$jar" || exit 1
        CLASSPATH=$jar app_process / PanelPower "$1"
        exit "$?"
    )
    restore_panel() {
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

    case $1 in
        status)
            if [ ! -e "$saved" ]; then echo off
            elif active; then echo on
            else fail 'session interrupted, run perf_mode.sh off'
            fi
            exit 0 ;;
        off) restore_panel; exit $? ;;
        on) [ ! -e "$saved" ] || fail 'session exists' ;;
        *) exit 2 ;;
    esac

    asleep && locked || fail 'start with the phone asleep and locked'
    dumpsys battery | grep -E '(USB|AC) powered: true' >/dev/null || fail 'USB or AC power required'
    [ "$(panel)" = Off ] || fail 'expected a single powered-off panel'
    display check || fail 'display API unavailable'
    stay=$(settings get global stay_on_while_plugged_in) || exit 1
    auto=$(settings get system screen_brightness_mode) || exit 1
    level=$(settings get system screen_brightness) || exit 1
    case $stay:$auto:$level in *[!0-9:]*|:*|*::*|*:) fail 'unknown display settings' ;; esac

    echo "$boot $stay $auto $level" > "$saved.tmp" && mv "$saved.tmp" "$saved" || exit 1
    trap 'restore_panel || echo "perf_mode: retry perf_mode.sh off" >&2' EXIT
    trap 'exit 1' INT HUP TERM
    settings put system screen_brightness_mode 0 || exit 1
    settings put system screen_brightness 2 || exit 1
    settings put global stay_on_while_plugged_in "$((stay | 3))" || exit 1
    input keyevent KEYCODE_WAKEUP || exit 1
    for i in 1 2 3 4 5; do
        sleep 0.25
        if awake && [ "$(panel)" = On ]; then break; fi
    done
    awake && [ "$(panel)" = On ] || fail 'could not keep locked display awake'
    display off && active || fail 'physical display did not power off'
    trap - EXIT INT HUP TERM
)

control() {
    if [ -n "${PERF_MODE_CTL-}" ]; then
        "$PERF_MODE_CTL" "$1"
    else
        panel_control "$1"
    fi
}

policy() {
    # Older dash can reuse the failed command status inside an EXIT trap.
    current=$(control status </dev/null; exit $?) || return 1
    case $current in on|off) return 0 ;; *) return 1 ;; esac
}

switch_to() {
    [ "$current" = "$1" ] && return 0
    control "$1" </dev/null >&2 && policy && [ "$current" = "$1" ]
}

# An external sleep can invalidate the panel state. Still restore saved settings.
disable() {
    if [ -z "${PERF_MODE_CTL-}" ]; then
        control off </dev/null >&2 && policy && [ "$current" = off ]
    else
        policy && switch_to off
    fi
}

fail() {
    echo "perf_mode: $*" >&2
    exit 125
}

# Serialize transitions on fd 8. Each active wrapper holds a shared lock on fd 9.
# The restore marker belongs to the whole group, never to one particular PID.
finish() {
    result=$?
    trap - EXIT
    trap '' INT TERM HUP
    if ! flock -x 8 8>&8; then
        echo 'perf_mode: cleanup lock failed' >&2
    elif [ -f "$restore" ] && flock -xn 9 9>&9; then
        if disable; then
            rm -f "$restore"
        else
            echo 'perf_mode: restore failed, check status and retry off' >&2
        fi
    fi
    exit "$result"
}

stop_child() {
    trap '' INT TERM HUP
    kill -TERM "$child" 2>/dev/null
    wait "$child" 2>/dev/null
    exit "$1"
}

session() {
    flock -x 8 8>&8 || fail 'cannot lock session'
    if [ "$action" = off ]; then
        flock -xn 9 9>&9 || fail 'a command is still running'
        disable || fail 'cannot switch off'
        rm -f "$restore"
        return
    fi
    policy || fail 'controller unavailable or unknown policy'
    case $action in
        status) echo "$current"; return ;;
        on)
            switch_to on || fail 'cannot switch on'
            rm -f "$restore"
            return ;;
    esac

    flock -s 9 9>&9 || fail 'cannot hold session'
    trap finish EXIT
    if [ "$current" = off ]; then
        : > "$restore" || fail 'cannot record prior policy'
        switch_to on || fail 'cannot enable policy'
    fi
    flock -u 8 8>&8 || fail 'cannot release transition lock'

    # Keep the original stdin even for non-interactive shells. Never evaluate argv.
    env -- "$@" <&7 7<&- 8>&- 9>&- &
    child=$!
    trap 'stop_child 130' INT
    trap 'stop_child 143' TERM
    trap 'stop_child 129' HUP
    wait "$child"
    exit "$?"
}

# DEX JAR built from PanelPower.java. See README.md for the rebuild command.
panel_jar() {
    printf '%s' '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
AEIAAABiCAAAAAA=' | base64 -d
}

state=${PERF_MODE_STATE_DIR:-/data/local/tmp/.perf-mode}
restore=$state/restore
(umask 077; mkdir -p "$state") || fail 'cannot create state directory'
[ ! -L "$state" ] && [ "$(stat -c '%u:%a' "$state")" = "$(id -u):700" ] ||
    fail 'state directory must be private and owned by the caller'
# Keep locks open through the EXIT trap. Android mksh needs the explicit fd
# redirections on flock above to inherit descriptors opened with exec.
exec 8>>"$state/control" 9>>"$state/users"
session "$@" 7<&0
