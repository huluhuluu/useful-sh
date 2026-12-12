#!/system/bin/sh
# Hold the selected performance policy for one foreground command or a manual session.
# Run as the caller. Only the fixed controller verbs may go through su.
usage() {
    echo 'usage: perf_mode.sh on|off|status'
    echo '       perf_mode.sh [--] COMMAND [ARG ...]'
}

case ${1-} in
    -h|--help) usage; exit 0 ;;
    on|off|status) action=$1; shift; [ "$#" -eq 0 ] || { usage >&2; exit 2; } ;;
    *) action=run
       if [ "${1-}" = -- ]; then shift; fi
       [ "$#" -gt 0 ] || { usage >&2; exit 2; } ;;
esac

panel=
if [ -z "${PERF_MODE_CTL-}" ]; then
    case $0 in
        */*) controller_dir=${0%/*} ;;
        *) controller_dir=. ;;
    esac
    if [ -x "$controller_dir/perf_mode_panel.sh" ]; then
        panel=$controller_dir/perf_mode_panel.sh
    fi
fi

control() {
    if [ -n "${PERF_MODE_CTL-}" ]; then
        "$PERF_MODE_CTL" "$1"
    elif [ -n "$panel" ]; then
        PERF_MODE_STATE_DIR=$state "$panel" "$1"
    else
        # Only an administrator-installed controller may change a device policy.
        case $1 in
            status) su -mm -c 'D=/data/adb/modules/npz_idle_screen
                if [ -f "$D/perf_mode_idle.sh" ]; then
                    exec /system/bin/sh "$D/perf_mode_idle.sh" status
                fi
                P=/vendor/etc/pwr/OffScreenPowerOptFeature.xml
                pid=$(pidof poweropt-service) && [ -n "$pid" ] &&
                cmp -s "$D/${P##*/}" "/proc/$pid/root$P" && echo on' ;;
            on|off) su -mm -c "/system/bin/sh /data/adb/modules/npz_idle_screen/perf_mode_idle.sh $1" ;;
        esac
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
    if [ -n "$panel" ]; then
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

state=${PERF_MODE_STATE_DIR:-/data/local/tmp/zjh/test/.perf-mode}
restore=$state/restore
(umask 077; mkdir -p "$state") || fail 'cannot create state directory'
[ ! -L "$state" ] && [ "$(stat -c '%u:%a' "$state")" = "$(id -u):700" ] ||
    fail 'state directory must be private and owned by the caller'
# Keep locks open through the EXIT trap. Android mksh needs the explicit fd
# redirections on flock above to inherit descriptors opened with exec.
exec 8>>"$state/control" 9>>"$state/users"
session "$@" 7<&0
