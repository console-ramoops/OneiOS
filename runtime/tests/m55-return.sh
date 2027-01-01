#!/bin/sh
# Exercise the M55 launcher with private guard/service/process fixtures only.
# ONEIOS_KEEP_TEST_TMP=1 preserves fixture trees and retires lock directories
# by renaming them; set TMPDIR to ignored out/ for local runs.
set -eu
SELF=$(cd "$(dirname "$0")" && pwd)/$(basename "$0")
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
LAUNCHER=$ROOT/runtime/scripts/oneios_m55_takeover.sh
TEST_SH=${ONEIOS_TEST_SH:-sh}
if [ "$(id -u)" -eq 0 ]; then
    command -v setpriv >/dev/null 2>&1 || { echo "m55-return: run as non-root (or install setpriv)" >&2; exit 1; }
    exec setpriv --reuid=65534 --regid=65534 --clear-groups --no-new-privs -- "$TEST_SH" "$SELF"
fi
REAL_TIMEOUT=$(command -v timeout)
REAL_HEAD=$(command -v head)
REAL_RMDIR=$(command -v rmdir)
export REAL_TIMEOUT REAL_HEAD REAL_RMDIR
if [ "${M55_RETURN_BOUNDED:-0}" != 1 ]; then
    M55_RETURN_BOUNDED=1; export M55_RETURN_BOUNDED
    exec "$REAL_TIMEOUT" -k 2 90 "$TEST_SH" "$SELF"
fi
T=$(mktemp -d "${TMPDIR:-/tmp}/oneios-m55-return.XXXXXX")
LAUNCH_PID=
OTHER_PID=
CHECK_LOG_PID=
cleanup() {
    if [ -n "$LAUNCH_PID" ]; then kill -TERM "$LAUNCH_PID" 2>/dev/null || true; wait "$LAUNCH_PID" 2>/dev/null || true; fi
    if [ -n "$OTHER_PID" ]; then kill -TERM "$OTHER_PID" 2>/dev/null || true; wait "$OTHER_PID" 2>/dev/null || true; fi
    if [ -n "$CHECK_LOG_PID" ]; then kill -TERM "$CHECK_LOG_PID" 2>/dev/null || true; wait "$CHECK_LOG_PID" 2>/dev/null || true; fi
    if [ "${ONEIOS_KEEP_TEST_TMP:-0}" = 1 ]; then
        echo "m55-return: fixtures preserved at $T"
    else
        case $T in */oneios-m55-return.*) rm -rf "$T" ;; esac
    fi
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
fail() {
    echo "m55-return: FAIL: $*" >&2
    if [ -n "${BASE:-}" ] && [ -r "$BASE/takeover.log" ]; then sed -n '1,90p' "$BASE/takeover.log" >&2; fi
    if [ -n "${FIXTURE:-}" ] && [ -r "$FIXTURE/events" ]; then sed -n '1,90p' "$FIXTURE/events" >&2; fi
    if [ -n "${FIXTURE:-}" ] && [ -r "$FIXTURE/kills" ]; then sed -n '1,90p' "$FIXTURE/kills" >&2; fi
    exit 1
}
has() { grep -F -- "$2" "$1" >/dev/null || fail "$CASE missing '$2' in $1"; }
absent() { if [ -f "$1" ] && grep -F -- "$2" "$1" >/dev/null; then fail "$CASE unexpected '$2' in $1"; fi; }

mkdir -p "$T/bin"
cat > "$T/bin/xnuhost" <<'MOCK'
#!/bin/sh
set -eu
case $1 in
    --volume-hold)
        printf '%s\n' "$$" > "$FIXTURE/guard.native.pid"
        mkdir -p "$ONEIOS_TEST_ROOT/proc/$$"
        ln -s "$ONEIOS_TEST_ROOT/data/local/tmp/oneios-m55/rt/bin/xnuhost" "$ONEIOS_TEST_ROOT/proc/$$/exe"
        [ "$#" -ge 6 ] && [ "$2" = --session-dir ] || exit 2
        session_dir=$3
        shift 3
        feed=no
        if [ "$1" = --feed-watchdogs ]; then feed=yes; shift; fi
        [ "$#" -eq 3 ] && [ "$feed" = "$EXPECT_FEED" ] || exit 2
        [ "$(cat "$session_dir/volume.token")" = "$1" ] || exit 2
        [ "$2" = "$ONEIOS_TEST_ROOT/dev/input/event0" ] && [ "$3" = "$ONEIOS_TEST_ROOT/dev/input/event3" ] || exit 2
        echo "guard --session-dir $session_dir feed=$feed" >> "$FIXTURE/events"
        case $SCENARIO in
            no-ready) exit 2 ;;
            wrong-ready) printf 'not-ready\n' ;;
            stuck-ready) IFS= read -r ignored < "$FIXTURE/guard.control"; exit 2 ;;
            *) printf 'ready\n' ;;
        esac
        printf 'guard\n' > "$FIXTURE/guard.ready"
        IFS= read -r action < "$FIXTURE/guard.control"
        if [ "$action" = single ]; then
            printf 'single\n' > "$FIXTURE/guard.ack"
            IFS= read -r action < "$FIXTURE/guard.control"
        fi
        case $action in
            chord) exit 42 ;;
            request) [ -f "$session_dir/return.request" ]; exit 43 ;;
            fail) exit 2 ;;
            *) exit 2 ;;
        esac
        ;;
    --prop-wait)
        [ "$#" -eq 3 ] && [ "$2" = 5 ] || exit 2
        echo "prop-wait $3" >> "$FIXTURE/events"
        if [ "$SCENARIO" = stop-failed ] && [ "$3" = init.svc.surfaceflinger=stopped ]; then exit 1; fi
        if [ "$SCENARIO" = restore-wait-failed ] && [ "$3" = "init.svc.$FAIL_RESTORE_SERVICE=running" ]; then exit 1; fi
        exit 0
        ;;
esac
[ "${TU_DEBUG:-}" = sysmem,nocb,noubwc ] && [ "${ONEIOS_A6XX_FEEDBACK_PRIM_MODE:-}" = overlap ] || exit 2
printf '%s\n' "$$" > "$FIXTURE/runtime.pid"
if [ "$SCENARIO" = runtime-stubborn ]; then
    trap '' TERM
else
    trap 'echo runtime-drop >> "$FIXTURE/events"; exit 0' TERM
fi
printf '%s\n' "$@" > "$FIXTURE/runtime.args"
printf 'IR3=%s,%s,%s\n' "${ONEIOS_IR3_SCHED_PRESSURE:-default}" "${ONEIOS_IR3_RA_RETRY:-default}" "${ONEIOS_IR3_TEX_BURST:-default}" > "$FIXTURE/runtime.env"
: > "$FIXTURE/runtime.started"
echo runtime >> "$FIXTURE/events"
exec 5<> "$FIXTURE/runtime.finish"
printf 'runtime\n' > "$FIXTURE/runtime.ready"
if IFS= read -r result <&5; then exit "$result"; fi
exit 2
MOCK
cat > "$T/bin/stop" <<'MOCK'
#!/bin/sh
echo "stop $1" >> "$FIXTURE/events"
MOCK
cat > "$T/bin/start" <<'MOCK'
#!/bin/sh
echo "start $1" >> "$FIXTURE/events"
if [ "$SCENARIO" = restore-start-failed ] && [ "$1" = surfaceflinger ]; then exit 1; fi
MOCK
cat > "$T/bin/lshal" <<'MOCK'
#!/bin/sh
[ "$*" = 'wait android.hardware.graphics.composer@2.1::IComposer/default' ] || exit 2
echo "lshal $*" >> "$FIXTURE/events"
[ "$SCENARIO" != composer-registration-failed ]
MOCK
cat > "$T/bin/pidof" <<'MOCK'
#!/bin/sh
[ "$*" = 'xnuhost ikernel ikernel-gpuhost' ] || exit 2
if [ "$SCENARIO" = foreign-session ]; then printf '732\n'
elif [ -f "$FIXTURE/runtime.started" ]; then printf '731 732 733 734 735 1 garbage ../ 0\n'
else exit 1; fi
MOCK
cat > "$T/bin/kill-runtime" <<'MOCK'
#!/bin/sh
printf '%s %s\n' "$1" "$2" >> "$FIXTURE/kills"
if [ "$2" = 731 ] && [ -f "$FIXTURE/runtime.pid" ]; then
    if [ "$1" != -TERM ] || [ "$SCENARIO" != runtime-stubborn ]; then
        target=$(cat "$FIXTURE/runtime.pid")
        if kill "$1" "$target" 2>/dev/null; then
            echo "runtime-signal $1 $target" >> "$FIXTURE/events"
        else
            echo "runtime-signal-missing $1 $target" >> "$FIXTURE/events"
        fi
    fi
fi
MOCK
cat > "$T/bin/sha256sum" <<'MOCK'
#!/bin/sh
[ "$*" = '-c -' ] || exit 2
IFS= read -r line
[ "$line" = 'c3ebac0eb14515e38057bb28dbd760d1892de78c6a192e5fe0a9310460d9d796  libvulkan_freedreno.so' ]
MOCK
cat > "$T/bin/timeout" <<'MOCK'
#!/bin/sh
printf '%s\n' "$*" >> "$FIXTURE/timeouts"
if [ "$*" = '-k 1 1 head -n 1' ]; then printf '%s\n' "$$" > "$FIXTURE/deadline.timeout.pid"; fi
exec "$REAL_TIMEOUT" "$@"
MOCK
cat > "$T/bin/head" <<'MOCK'
#!/bin/sh
printf '%s\n' "$$" > "$FIXTURE/deadline.head.pid"
exec "$REAL_HEAD" "$@"
MOCK
cat > "$T/bin/sleep" <<'MOCK'
#!/bin/sh
echo 'unexpected shell sleep' >> "$FIXTURE/errors"
exit 2
MOCK
cat > "$T/bin/rmdir" <<'MOCK'
#!/bin/sh
if [ "${ONEIOS_KEEP_TEST_TMP:-0}" = 1 ]; then
    [ "$#" -eq 1 ] && [ "$1" = "$FIXTURE/data/local/tmp/oneios-m55/session/m55-launcher.lock" ] || exit 2
    exec mv "$1" "$FIXTURE/released-launcher.lock"
fi
exec "$REAL_RMDIR" "$@"
MOCK
chmod 700 "$T/bin/"*
PATH=$T/bin:$PATH; export PATH

new_case() {
    CASE=$1
    SCENARIO=$2
    FIXTURE=$T/$CASE
    ONEIOS_TEST_ROOT=$FIXTURE
    export CASE SCENARIO FIXTURE ONEIOS_TEST_ROOT
    BASE=$FIXTURE/data/local/tmp/oneios-m55
    RT=$BASE/rt
    BUNDLE=$BASE/ios/root/System/Library/Extensions/reims-graphics.bundle
    mkdir -p "$RT/bin" "$BUNDLE" "$BASE/ios/root/private/var" "$BASE/ios/disks" "$BASE/drv-736fa0b" "$FIXTURE/bin" "$FIXTURE/proc/731" "$FIXTURE/proc/732" "$FIXTURE/proc/733" "$FIXTURE/proc/734" "$FIXTURE/proc/735"
    cp "$T/bin/xnuhost" "$RT/bin/xnuhost"
    cp "$T/bin/kill-runtime" "$FIXTURE/bin/kill-runtime"
    cp "$T/bin/stop" "$RT/bin/ikernel"
    cp "$T/bin/stop" "$RT/bin/ikernel-gpuhost"
    cp "$T/bin/stop" "$BASE/ikernel-720p.sh"
    cp "$T/bin/stop" "$BASE/ikernel-gpuhost-720p.sh"
    : > "$BUNDLE/wire-version-3"
    : > "$BUNDLE/reims-graphics"
    : > "$BASE/ios/disks/disk0s1"
    ln -s "$RT/bin/xnuhost" "$FIXTURE/proc/731/exe"
    ln -s /other/runtime/bin/xnuhost "$FIXTURE/proc/732/exe"
    ln -s "$RT/bin/ikernel" "$FIXTURE/proc/733/exe"
    ln -s "$RT/bin/ikernel-gpuhost" "$FIXTURE/proc/734/exe"
    ln -s "$RT/bin/xnuhost (deleted)" "$FIXTURE/proc/735/exe"
    mkfifo "$FIXTURE/guard.ready" "$FIXTURE/guard.control" "$FIXTURE/guard.ack" "$FIXTURE/runtime.ready" "$FIXTURE/runtime.finish"
}
launch() {
    case ${1:-} in --check-keys) EXPECT_FEED=no ;; *) EXPECT_FEED=yes ;; esac
    export EXPECT_FEED
    if [ "$EXPECT_FEED" = no ]; then
        mkfifo "$BASE/return-check.log" "$FIXTURE/check.ready"
        # Observe the launcher's own readiness, after its PID and executable
        # checks. The native guard can report ready before the launcher is armed.
        awk -v log_path="$FIXTURE/check.log" -v ready_path="$FIXTURE/check.ready" '
            { print >> log_path; close(log_path) }
            /^recovery: ready / { print "ready" > ready_path; close(ready_path) }
        ' < "$BASE/return-check.log" &
        CHECK_LOG_PID=$!
    fi
    "$TEST_SH" "$LAUNCHER" "$@" > "$FIXTURE/console" 2>&1 &
    LAUNCH_PID=$!
}
await_guard() {
    IFS= read -r event < "$FIXTURE/guard.ready"
    [ "$event" = guard ] || fail 'guard event'
    if [ "$EXPECT_FEED" = no ]; then
        IFS= read -r event < "$FIXTURE/check.ready"
        [ "$event" = ready ] || fail 'launcher ready event'
    fi
}
await_runtime() { IFS= read -r event < "$FIXTURE/runtime.ready"; [ "$event" = runtime ] || fail 'runtime event'; }
reaped() {
    if [ -f "$FIXTURE/$1.pid" ]; then
        child=$(cat "$FIXTURE/$1.pid")
        if kill -0 "$child" 2>/dev/null; then fail "$CASE left $1 running/unreaped"; fi
    fi
}
finished() {
    expect=$1
    result=0
    wait "$LAUNCH_PID" || result=$?
    LAUNCH_PID=
    if [ -n "$CHECK_LOG_PID" ]; then
        wait "$CHECK_LOG_PID" || fail "$CASE key-check log reader failed"
        CHECK_LOG_PID=
        mv "$FIXTURE/check.log" "$BASE/return-check.log"
    fi
    [ "$result" -eq "$expect" ] || fail "$CASE exit=$result expected=$expect (see $BASE)"
    [ ! -e "$BASE/session/m55-launcher.lock" ] || fail "$CASE leftover lock"
    [ ! -e "$BASE/session/volume.token" ] || fail "$CASE leftover token"
    [ ! -e "$FIXTURE/errors" ] || fail "$CASE attempted sleep"
    reaped guard.native
    reaped deadline.timeout
    reaped deadline.head
}
no_services() { absent "$FIXTURE/events" 'stop '; absent "$FIXTURE/events" 'start '; [ ! -e "$FIXTURE/runtime.started" ] || fail 'runtime started'; }
restore_attempted() {
    has "$FIXTURE/events" 'start vendor.qti.hardware.display.composer'
    has "$FIXTURE/events" 'start surfaceflinger'
    has "$FIXTURE/events" 'start zygote'
    has "$FIXTURE/events" 'start zygote_secondary'
    has "$FIXTURE/events" 'prop-wait init.svc.vendor.qti.hardware.display.composer=running'
    has "$FIXTURE/events" 'prop-wait init.svc.surfaceflinger=running'
    has "$FIXTURE/events" 'prop-wait init.svc.zygote=running'
    has "$FIXTURE/events" 'prop-wait init.svc.zygote_secondary=running'
    has "$FIXTURE/events" 'lshal wait android.hardware.graphics.composer@2.1::IComposer/default'
    has "$FIXTURE/timeouts" '-k 1 10 lshal wait android.hardware.graphics.composer@2.1::IComposer/default'
    awk '/^lshal wait / { registered = 1 } /^start (surfaceflinger|zygote|zygote_secondary)$/ && !registered { exit 1 }' "$FIXTURE/events" || fail 'framework started before composer registration gate'
}
restored() {
    restore_attempted
    has "$BASE/takeover.log" 'Android service restore verified'
    has "$BASE/takeover.log" 'One UI restore complete'
    has "$BASE/takeover.log" 'start-takeover-m55 (standalone)'
    absent "$BASE/takeover.log" 'restore NOT verified'
}

new_case foreign-existing foreign-session
launch
finished 2
no_services
absent "$FIXTURE/events" 'guard '
has "$BASE/takeover.log" 'runtime already running'
echo 'm55-return: foreign live runtime refuses guard and takeover OK'

new_case missing-readiness no-ready
launch
finished 1
no_services
echo 'm55-return: missing readiness refuses takeover OK'

new_case stalled-readiness stuck-ready
launch
finished 1
no_services
has "$FIXTURE/timeouts" '-k 1 5 sh -c'
echo 'm55-return: stalled readiness is bounded and refuses takeover OK'

new_case invalid-readiness wrong-ready
launch
finished 1
no_services
echo 'm55-return: invalid readiness refuses takeover OK'

new_case check-keys normal
launch --check-keys
await_guard
printf 'single\n' > "$FIXTURE/guard.control"
IFS= read -r event < "$FIXTURE/guard.ack"
[ "$event" = single ] || fail 'single-key ack'
kill -0 "$LAUNCH_PID" || fail 'single key returned'
no_services
printf 'chord\n' > "$FIXTURE/guard.control"
finished 0
no_services
has "$BASE/return-check.log" 'Volume Up + Volume Down return'
has "$FIXTURE/events" 'feed=no'
absent "$FIXTURE/events" 'feed=yes'
absent "$BASE/return-check.log" 'One UI restore complete'
absent "$BASE/return-check.log" 'start-takeover-m55'
echo 'm55-return: --check-keys, single key and chord without service/watchdog changes OK'

new_case check-keys-missing-readiness no-ready
launch --check-keys
finished 1
no_services
has "$FIXTURE/events" 'feed=no'
absent "$FIXTURE/events" 'feed=yes'
echo 'm55-return: --check-keys without readiness fails closed without service/watchdog changes OK'

new_case check-keys-guard-failure normal
launch --check-keys
await_guard
echo single > "$FIXTURE/guard.control"
IFS= read -r event < "$FIXTURE/guard.ack"
[ "$event" = single ] || fail 'single-key ack'
echo fail > "$FIXTURE/guard.control"
finished 1
no_services
has "$FIXTURE/events" 'feed=no'
absent "$FIXTURE/events" 'feed=yes'
has "$BASE/return-check.log" 'guard failed (status=2)'
absent "$BASE/return-check.log" 'One UI restore complete'
echo 'm55-return: --check-keys guard failure fails closed without service/watchdog changes OK'

new_case check-keys-return-request normal
launch --check-keys
await_guard
echo 'return request fixture' > "$BASE/session/return.request"
echo request > "$FIXTURE/guard.control"
finished 1
no_services
has "$FIXTURE/events" 'feed=no'
absent "$FIXTURE/events" 'feed=yes'
has "$BASE/return-check.log" 'check-keys incomplete; return.request is not a physical chord'
absent "$BASE/return-check.log" 'Volume Up + Volume Down return'
echo 'm55-return: --check-keys return.request cannot pass as a physical chord OK'

new_case chord normal
launch
await_guard
await_runtime
has "$FIXTURE/timeouts" "-k 10 600 $RT/bin/xnuhost"
has "$FIXTURE/runtime.args" "ikernel-bin=$BASE/ikernel-720p.sh"
has "$FIXTURE/runtime.args" "ikernel-gpu-host=$BASE/ikernel-gpuhost-720p.sh"
has "$FIXTURE/runtime.args" 'thermal-cap=1'
has "$FIXTURE/runtime.args" 'thermal-cap-uclamp-max=448'
has "$FIXTURE/runtime.args" 'ikernel-realtime=0'
has "$FIXTURE/runtime.env" 'IR3=default,default,default'
has "$FIXTURE/events" 'feed=yes'
printf 'single\n' > "$FIXTURE/guard.control"
IFS= read -r event < "$FIXTURE/guard.ack"
[ "$event" = single ] && kill -0 "$LAUNCH_PID" || fail 'single key ended takeover'
absent "$FIXTURE/events" 'start '
printf 'chord\n' > "$FIXTURE/guard.control"
finished 0
restored
has "$BASE/takeover.log" 'Volume Up + Volume Down return'
has "$FIXTURE/events" 'runtime-drop'
has "$FIXTURE/timeouts" '-k 1 1 head -n 1'
absent "$BASE/takeover.log" 'runtime cleanup deadline; forcing'
has "$FIXTURE/kills" '-TERM 731'
has "$FIXTURE/kills" '-KILL 733'
has "$FIXTURE/kills" '-KILL 734'
absent "$FIXTURE/kills" ' 732'
absent "$FIXTURE/kills" ' 735'
absent "$FIXTURE/kills" ' 1'
echo 'm55-return: chord restores Android; only exact runtime executable paths killed OK'

new_case runtime-cleanup-deadline runtime-stubborn
launch
await_guard
await_runtime
printf 'chord\n' > "$FIXTURE/guard.control"
finished 0
restored
has "$BASE/takeover.log" 'runtime cleanup deadline; forcing remaining processes'
has "$FIXTURE/kills" '-KILL 731'
absent "$FIXTURE/events" 'runtime-drop'
echo 'm55-return: unresponsive runtime forced after bounded TERM cleanup window OK'

new_case request normal
IR3=0; export IR3
launch
await_guard
await_runtime
has "$FIXTURE/runtime.env" 'IR3=0,0,0'
printf 'thermal return fixture\n' > "$BASE/session/return.request"
printf 'request\n' > "$FIXTURE/guard.control"
finished 0
restored
has "$BASE/takeover.log" 'return.request return'
unset IR3
echo 'm55-return: return.request restores Android and IR3 override retained OK'

new_case guard-failure normal
launch
await_guard
await_runtime
printf 'fail\n' > "$FIXTURE/guard.control"
finished 1
restored
echo 'm55-return: armed guard failure fails closed OK'

new_case runtime-exit normal
launch
await_guard
await_runtime
printf '0\n' > "$FIXTURE/runtime.finish"
finished 0
restored
echo 'm55-return: runtime exit restores Android and stops guard OK'

new_case runtime-timeout normal
launch 1
await_guard
await_runtime
finished 124
restored
echo 'm55-return: runtime deadline restores Android and stops guard OK'

new_case stop-failure stop-failed
launch
await_guard
finished 1
restored
[ ! -e "$FIXTURE/runtime.started" ] || fail 'runtime launched after stop failed'
echo 'm55-return: bounded failed service stop restores Android without runtime OK'

new_case signal-return normal
launch
await_guard
await_runtime
kill -TERM "$LAUNCH_PID"
finished 143
restored
echo 'm55-return: termination interrupts runtime wait and restores Android OK'

restore_wait_failure() {
    new_case "$1" restore-wait-failed
    FAIL_RESTORE_SERVICE=$2; export FAIL_RESTORE_SERVICE
    launch
    await_guard
    await_runtime
    if [ "$3" = runtime ]; then printf '0\n' > "$FIXTURE/runtime.finish"; else printf 'chord\n' > "$FIXTURE/guard.control"; fi
    finished 1
    restore_attempted
    has "$BASE/takeover.log" "$FAIL_RESTORE_SERVICE running wait failed"
    has "$BASE/takeover.log" 'restore NOT verified'
    absent "$BASE/takeover.log" 'Android service restore verified'
    absent "$BASE/takeover.log" 'One UI restore complete'
    echo "m55-return: $FAIL_RESTORE_SERVICE restore wait failure overrides success OK"
}
restore_wait_failure restore-composer vendor.qti.hardware.display.composer runtime
restore_wait_failure restore-surfaceflinger surfaceflinger chord
restore_wait_failure restore-zygote zygote chord
restore_wait_failure restore-secondary zygote_secondary chord

new_case restore-start restore-start-failed
launch
await_guard
await_runtime
printf 'chord\n' > "$FIXTURE/guard.control"
finished 1
restore_attempted
has "$BASE/takeover.log" 'surfaceflinger start failed'
has "$BASE/takeover.log" 'restore NOT verified'
absent "$BASE/takeover.log" 'Android service restore verified'
absent "$BASE/takeover.log" 'One UI restore complete'
echo 'm55-return: restore start failure is nonzero even when property wait succeeds OK'

new_case composer-registration composer-registration-failed
launch
await_guard
await_runtime
printf 'chord\n' > "$FIXTURE/guard.control"
finished 1
restore_attempted
has "$BASE/takeover.log" 'composer binder registration wait failed'
has "$BASE/takeover.log" 'restore NOT verified'
absent "$BASE/takeover.log" 'One UI restore complete'
echo 'm55-return: composer registration failure still attempts framework restore without success marker OK'

new_case guard-pid-reuse normal
launch --check-keys
await_guard
printf 'single\n' > "$FIXTURE/guard.control"
IFS= read -r event < "$FIXTURE/guard.ack"
mkfifo "$FIXTURE/unrelated.wait"
"$TEST_SH" -c 'IFS= read -r line < "$1"' sh "$FIXTURE/unrelated.wait" > "$FIXTURE/unrelated.log" 2>&1 &
OTHER_PID=$!
mkdir -p "$ONEIOS_TEST_ROOT/proc/$OTHER_PID"
ln -s /unrelated/executable "$ONEIOS_TEST_ROOT/proc/$OTHER_PID/exe"
printf '%s\n' "$OTHER_PID" > "$BASE/session/m55-launcher.lock/guard.pid"
kill -TERM "$LAUNCH_PID"
finished 143
no_services
kill -0 "$OTHER_PID" || fail 'unrelated guard PID signalled'
has "$BASE/return-check.log" "guard PID $OTHER_PID not this runtime; not signalled"
kill -TERM "$OTHER_PID"
wait "$OTHER_PID" 2>/dev/null || true
OTHER_PID=
echo 'm55-return: changed guard PID executable is not signalled; owned wrapper stops real guard OK'
