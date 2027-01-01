#!/system/bin/sh
# Standalone SM-M558B takeover; requires xnuhost's session-aware --volume-hold.
# Usage: sh oneios_m55_takeover.sh [TIMEOUT_S]  (default: 600)
#        sh oneios_m55_takeover.sh --check-keys
# IR3=0 disables the three existing IR3 tuning switches; LOCKSCREEN=0 restores
# the original managed SpringBoard preferences. Neither changes recovery.
set -u
umask 077

MODE=takeover
TIMEOUT_S=600
case ${1:-} in
    --check-keys) MODE=check; shift ;;
    --*) echo "usage: $0 [TIMEOUT_S | --check-keys]" >&2; exit 2 ;;
    ?*) TIMEOUT_S=$1; shift ;;
esac
[ "$#" -eq 0 ] || { echo "unexpected arguments" >&2; exit 2; }
case $TIMEOUT_S in ''|*[!0-9]*) echo "TIMEOUT_S must be 1..3600" >&2; exit 2 ;; esac
[ "$TIMEOUT_S" -ge 1 ] && [ "$TIMEOUT_S" -le 3600 ] || exit 2

PREFIX=${ONEIOS_TEST_ROOT:-}
if [ -n "$PREFIX" ]; then
    # A root caller must never redirect privileged service/process operations
    # through a fixture tree or commands supplied by an unprivileged caller.
    [ "$(id -u)" -ne 0 ] || { echo "refusing fixture mode as root" >&2; exit 2; }
    case $PREFIX in /*) ;; *) echo "fixture root must be absolute" >&2; exit 2 ;; esac
    KILL_RT=$PREFIX/bin/kill-runtime
else
    [ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 2; }
    PATH="/data/adb/ksu/bin:/system/bin:/vendor/bin:/sbin:$PATH"
    export PATH
    KILL_RT=kill
fi

DRV=736fa0b
RES=720p
TU_DEBUG_VAL=sysmem,nocb,noubwc
FEEDBACK_VAL=overlap
IR3_VAL=${IR3:-1}
LOCKSCREEN_VAL=${LOCKSCREEN:-1}
BASE=$PREFIX/data/local/tmp/oneios-m55
RT=$BASE/rt
XNU=$RT/bin/xnuhost
DRV_DIR=$BASE/drv-$DRV
IOS=$BASE/ios
ROOT=$IOS/root
DATA=$BASE/data
SESSION=$BASE/session
SCRATCH=$BASE/scratch
PROC=$PREFIX/proc
KEY_UP=$PREFIX/dev/input/event0
KEY_DOWN=$PREFIX/dev/input/event3
COMPOSER=vendor.qti.hardware.display.composer
IK_BIN=$BASE/ikernel-720p.sh
GPU_BIN=$BASE/ikernel-gpuhost-720p.sh
SB_PLIST="$ROOT/private/var/Managed Preferences/mobile/com.apple.springboard.plist"
SB_ORIG=$BASE/sb-managed-orig.plist
SB_NOLOCK=$BASE/sb-managed-nolock.plist

[ -x "$XNU" ] || { echo "missing $XNU" >&2; exit 2; }
mkdir -p "$DATA" "$SESSION" "$SCRATCH" || exit 2
LOCK=$SESSION/m55-launcher.lock
mkdir "$LOCK" 2>/dev/null || { echo "another M55 launcher/check owns $LOCK" >&2; exit 2; }
READY_FIFO=$LOCK/ready
GUARD_STATUS=$LOCK/guard.status
GUARD_PID_FILE=$LOCK/guard.pid
CLEANUP_FIFO=$LOCK/cleanup.deadline
TOKEN=m55-$$-$(date +%s)
PARENT=$$
GUARD_PID=
GUARD_NATIVE_PID=
RUNTIME_PID=
PROP_PID=
TAKEOVER=0
ARMED=0
RESTORED=0

runtime_pids() {
    # pidof bounds the candidate set; never scan all of /proc or kill by name.
    for p in $(pidof xnuhost ikernel ikernel-gpuhost 2>/dev/null || true); do
        case $p in ''|*[!0-9]*|0|1) continue ;; esac
        [ "$p" != "$$" ] && [ "$p" != "$GUARD_NATIVE_PID" ] || continue
        exe=$(readlink "$PROC/$p/exe" 2>/dev/null || true)
        case $exe in
            "$RT/bin/xnuhost"|"$RT/bin/ikernel"|"$RT/bin/ikernel-gpuhost") printf '%s\n' "$p" ;;
        esac
    done
}

kill_rt_bins() {
    for p in $(runtime_pids); do "$KILL_RT" "-$1" "$p" 2>/dev/null || true; done
}

prop_wait() {
    "$XNU" --prop-wait 5 "init.svc.$1=$2" >/dev/null &
    PROP_PID=$!
    wait "$PROP_PID"
    prop_rc=$?
    PROP_PID=
    return "$prop_rc"
}

guard_is_ours() {
    case $1 in ''|*[!0-9]*|0|1) return 1 ;; esac
    [ "$(readlink "$PROC/$1/exe" 2>/dev/null)" = "$XNU" ]
}

signal_guard() {
    if guard_is_ours "$2"; then
        kill "-$1" "$2" 2>/dev/null || true
    else
        echo "recovery: guard PID $2 not this runtime; not signalled"
    fi
}

stop_guard() {
    if [ -r "$GUARD_PID_FILE" ]; then
        IFS= read -r GUARD_NATIVE_PID < "$GUARD_PID_FILE" || GUARD_NATIVE_PID=
    fi
    if [ ! -f "$GUARD_STATUS" ]; then
        signal_guard TERM "$GUARD_NATIVE_PID"
        signal_guard KILL "$GUARD_NATIVE_PID"
    fi
    if [ -n "$GUARD_PID" ]; then
        kill -TERM "$GUARD_PID" 2>/dev/null || true
        wait "$GUARD_PID" 2>/dev/null || true
        GUARD_PID=
    fi
}

stop_runtime() {
    if [ -n "$RUNTIME_PID" ] && mkfifo "$CLEANUP_FIFO" && exec 4<> "$CLEANUP_FIFO"; then
        # This gives xnuhost's TERM/Drop cleanup up to the old one-second
        # budget. It is not iOS graceful shutdown; return-graceful-ms is unchanged.
        (
            trap - EXIT HUP INT TERM USR1
            if timeout -k 1 1 head -n 1 <&4 >/dev/null; then exit 0; fi
            echo "recovery: runtime cleanup deadline; forcing remaining processes"
            kill_rt_bins KILL
            kill -KILL "$RUNTIME_PID" 2>/dev/null || true
        ) &
        cleanup_pid=$!
        kill_rt_bins TERM
        cleanup_rc=0
        wait "$RUNTIME_PID" 2>/dev/null || cleanup_rc=$?
        echo "recovery: runtime cleanup wait rc=$cleanup_rc"
        # mksh can answer 2 when the interrupted outer wait still owns this
        # job. That is not proof of exit: retain the full bounded TERM window.
        if [ "$cleanup_rc" -ne 2 ]; then printf 'done\n' >&4 || true; fi
        wait "$cleanup_pid" 2>/dev/null || true
        wait "$RUNTIME_PID" 2>/dev/null || true
        RUNTIME_PID=
        exec 4>&-
    else
        kill_rt_bins TERM
        if [ -n "$RUNTIME_PID" ]; then
            echo "recovery: cleanup deadline unavailable; forcing runtime stop"
            kill_rt_bins KILL
            kill -KILL "$RUNTIME_PID" 2>/dev/null || true
            wait "$RUNTIME_PID" 2>/dev/null || true
            RUNTIME_PID=
        fi
    fi
    kill_rt_bins KILL
}

restore_start() {
    if ! start "$1"; then
        echo "recovery: $1 start failed"
        restore_failed=1
    fi
}

restore_wait() {
    if ! prop_wait "$1" running; then
        echo "recovery: $1 running wait failed"
        restore_failed=1
    fi
}

restore_all() {
    restore_rc=$1
    [ "$RESTORED" -eq 0 ] || return 0
    RESTORED=1
    trap - EXIT
    trap '' HUP INT TERM USR1
    if [ -n "$PROP_PID" ]; then
        kill -TERM "$PROP_PID" 2>/dev/null || true
        wait "$PROP_PID" 2>/dev/null || true
        PROP_PID=
    fi
    if [ "$TAKEOVER" -eq 1 ]; then
        echo "recovery: restoring Android (rc=$restore_rc)"
        stop_runtime
        restore_failed=0
        # Keep the native watchdog feeder alive through service restoration
        # whenever it has not itself requested the return.
        restore_start "$COMPOSER"
        restore_wait "$COMPOSER"
        if ! timeout -k 1 10 lshal wait android.hardware.graphics.composer@2.1::IComposer/default; then
            echo "recovery: composer binder registration wait failed"
            restore_failed=1
        fi
        restore_start surfaceflinger
        restore_start zygote
        restore_start zygote_secondary
        restore_wait surfaceflinger
        restore_wait zygote
        restore_wait zygote_secondary
        if [ "$restore_failed" -eq 0 ]; then
            echo "recovery: Android service restore verified"
            echo "=== $(date -u +%Y-%m-%dT%H:%M:%SZ) One UI restore complete ==="
        else
            echo "recovery: restore NOT verified; Android services may still be stopped"
            [ "$restore_rc" -ne 0 ] || restore_rc=1
        fi
    fi
    stop_guard
    if [ "$(cat "$SESSION/volume.token" 2>/dev/null)" = "$TOKEN" ]; then rm -f "$SESSION/volume.token"; fi
    rm -f "$READY_FIFO" "$GUARD_STATUS" "$GUARD_STATUS.tmp" "$GUARD_PID_FILE" "$CLEANUP_FIFO"
    rmdir "$LOCK" 2>/dev/null || true
    # mksh otherwise replaces an exit from a signal trap with the last cleanup
    # command's status; a failed guard must still be a failed launcher.
    exit "$restore_rc"
}

guard_exited() {
    guard_rc=2
    if [ -r "$GUARD_STATUS" ]; then IFS= read -r guard_rc < "$GUARD_STATUS" || guard_rc=2; fi
    if [ "$ARMED" -ne 1 ]; then
        echo "recovery: guard ended before readiness (status=$guard_rc); refusing takeover"
        exit 1
    fi
    case $guard_rc in
        42) echo "recovery: Volume Up + Volume Down return"; exit 0 ;;
        43)
            if [ "$MODE" = check ]; then
                echo "recovery: check-keys incomplete; return.request is not a physical chord"
                exit 1
            fi
            echo "recovery: return.request return"
            exit 0
            ;;
        *) echo "recovery: guard failed (status=$guard_rc); returning to Android"; exit 1 ;;
    esac
}

trap 'restore_all $?' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
trap guard_exited USR1

if [ "$MODE" = check ]; then
    LOG=$BASE/return-check.log
    PREV_LOG=$BASE/return-check.prev.log
    START_MARKER=check-keys-m55
else
    LOG=$BASE/takeover.log
    PREV_LOG=$BASE/takeover.prev.log
    START_MARKER=start-takeover-m55
fi
if [ -f "$LOG" ]; then mv -f "$LOG" "$PREV_LOG" || exit 2; fi
exec >>"$LOG" 2>&1
echo "=== $(date -u +%Y-%m-%dT%H:%M:%SZ) $START_MARKER (standalone) TIMEOUT_S=$TIMEOUT_S DRV=$DRV RES=$RES TU_DEBUG=$TU_DEBUG_VAL FEEDBACK=$FEEDBACK_VAL IR3=$IR3_VAL LOCKSCREEN=$LOCKSCREEN_VAL ==="
[ -z "$(pidof xnuhost ikernel ikernel-gpuhost 2>/dev/null || true)" ] || { echo "runtime already running"; exit 2; }

if [ "$MODE" = takeover ]; then
    [ -d "$ROOT/System" ] && [ -d "$ROOT/private/var" ] || { echo "missing standalone rootfs $ROOT"; exit 2; }
    [ -f "$IOS/disks/disk0s1" ] || { echo "missing $IOS/disks/disk0s1"; exit 2; }
    BUNDLE=$ROOT/System/Library/Extensions/reims-graphics.bundle
    [ -f "$BUNDLE/wire-version-3" ] && [ -f "$BUNDLE/reims-graphics" ] || { echo "missing $BUNDLE"; exit 2; }
    [ -x "$IK_BIN" ] && [ -x "$GPU_BIN" ] && [ -x "$RT/bin/ikernel" ] && [ -x "$RT/bin/ikernel-gpuhost" ] || exit 2
    (cd "$DRV_DIR" && printf '%s  libvulkan_freedreno.so\n' c3ebac0eb14515e38057bb28dbd760d1892de78c6a192e5fe0a9310460d9d796 | sha256sum -c -) || exit 2
fi

rm -f "$SESSION/return.request"
printf '%s\n' "$TOKEN" > "$SESSION/volume.token" || exit 2
mkfifo "$READY_FIFO" || exit 2
(
    trap - EXIT HUP INT TERM USR1
    native_pid=
    trap 'if [ -n "$native_pid" ] && guard_is_ours "$native_pid"; then signal_guard TERM "$native_pid"; signal_guard KILL "$native_pid"; wait "$native_pid" 2>/dev/null || true; fi; exit 0' HUP INT TERM
    if [ "$MODE" = takeover ]; then set -- --feed-watchdogs; else set --; fi
    "$XNU" --volume-hold --session-dir "$SESSION" "$@" "$TOKEN" "$KEY_UP" "$KEY_DOWN" > "$READY_FIFO" &
    native_pid=$!
    printf '%s\n' "$native_pid" > "$GUARD_PID_FILE"
    wait "$native_pid"
    native_rc=$?
    printf '%s\n' "$native_rc" > "$GUARD_STATUS.tmp" && mv -f "$GUARD_STATUS.tmp" "$GUARD_STATUS"
    kill -USR1 "$PARENT" 2>/dev/null || true
) &
GUARD_PID=$!

# Both the FIFO open and read are bounded. No readiness or an old helper must
# leave Android untouched, even if it stays alive without producing output.
if ! timeout -k 1 5 sh -c 'IFS= read -r line < "$1" && [ "$line" = ready ]' sh "$READY_FIFO"; then
    echo "recovery: guard readiness failed; refusing takeover"
    exit 1
fi
IFS= read -r GUARD_NATIVE_PID < "$GUARD_PID_FILE" || exit 1
case $GUARD_NATIVE_PID in ''|*[!0-9]*|0|1) exit 1 ;; esac
kill -0 "$GUARD_NATIVE_PID" 2>/dev/null || { echo "recovery: guard died during handshake"; exit 1; }
guard_is_ours "$GUARD_NATIVE_PID" || { echo "recovery: guard executable does not match runtime"; exit 1; }
ARMED=1
[ ! -f "$GUARD_STATUS" ] || guard_exited
echo "recovery: ready (Volume Up + Volume Down, session=$SESSION)"

if [ "$MODE" = check ]; then
    echo "recovery: check-keys only; Android services remain untouched"
    wait "$GUARD_PID" || true
    guard_exited
fi

if [ -f "$SB_PLIST" ]; then
    [ -f "$SB_ORIG" ] || cp -f "$SB_PLIST" "$SB_ORIG" || exit 2
    if [ "$LOCKSCREEN_VAL" = 1 ] && [ -f "$SB_NOLOCK" ]; then cat "$SB_NOLOCK" > "$SB_PLIST" || exit 2
    elif [ "$LOCKSCREEN_VAL" = 0 ] && [ -f "$SB_ORIG" ]; then cat "$SB_ORIG" > "$SB_PLIST" || exit 2; fi
fi

stop_service() {
    stop "$1" || return 1
    prop_wait "$1" stopped
}
TAKEOVER=1
stop_service zygote_secondary && stop_service zygote && stop_service surfaceflinger && stop_service "$COMPOSER" || { echo "service stop failed; refusing runtime launch"; exit 1; }

if [ "$IR3_VAL" = 0 ]; then
    export ONEIOS_IR3_SCHED_PRESSURE=0 ONEIOS_IR3_RA_RETRY=0 ONEIOS_IR3_TEX_BURST=0
fi
echo "Launching xnuhost (720p all-sysmem, runtime timeout ${TIMEOUT_S}s)"
env TU_DEBUG="$TU_DEBUG_VAL" ONEIOS_A6XX_FEEDBACK_PRIM_MODE="$FEEDBACK_VAL" \
    timeout -k 10 "$TIMEOUT_S" "$XNU" \
    --runtime "$RT" --data "$DATA" --session "$SESSION" \
    --mode takeover --display drm \
    --set engine=ikernel --set session-mode=takeover --set bridges=0 \
    --set ikernel-bin="$IK_BIN" --set ikernel-root="$ROOT" \
    --set ikernel-scratch="$SCRATCH" --set ikernel-gpu-host="$GPU_BIN" \
    --set ikernel-gpu-driver="$DRV_DIR" --set ikernel-realtime=0 \
    --set thermal-cap=1 --set thermal-cap-uclamp-max=448 --set hz=60 \
    --set hw-backend=treble --set hw-backend-fallback=1 &
RUNTIME_PID=$!
wait "$RUNTIME_PID"
rc=$?
RUNTIME_PID=
echo "xnuhost exited with rc=$rc"
exit "$rc"
