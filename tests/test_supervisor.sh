#!/usr/bin/env bash
# Host-side, non-root unit tests for s6-supervisor.sh against fixture s6-rc.d trees.
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SUP="${REPO_ROOT}/s6-supervisor.sh"
# shellcheck source=tests/lib.sh
source "${REPO_ROOT}/tests/lib.sh"

SCRATCH="$(mktemp -d)"
# shellcheck disable=SC2317
cleanup_all() {
    chmod -R u+w "$SCRATCH" 2>/dev/null || true
    rm -rf "$SCRATCH"
}
trap cleanup_all EXIT

# Create a fresh fixture directory under SCRATCH and print its path.
new_fixture() {
    local name=$1
    local dir="${SCRATCH}/${name}"
    rm -rf "$dir"
    mkdir -p "${dir}/s6-rc.d/user/contents.d"
    printf 'bundle\n' > "${dir}/s6-rc.d/user/type"
    printf '%s\n' "$dir"
}

# Add a bundle to a fixture s6-rc.d tree.
add_bundle() {
    local rc_dir=$1 name=$2
    shift 2
    mkdir -p "${rc_dir}/${name}/contents.d"
    printf 'bundle\n' > "${rc_dir}/${name}/type"
    local item
    for item in "$@"; do
        : > "${rc_dir}/${name}/contents.d/${item}"
    done
}

# Add a longrun service to a fixture s6-rc.d tree.
add_longrun() {
    local rc_dir=$1 name=$2 run_body=$3 finish_body=${4:-}
    mkdir -p "${rc_dir}/${name}/dependencies.d"
    printf 'longrun\n' > "${rc_dir}/${name}/type"
    printf '%s\n' "$run_body" > "${rc_dir}/${name}/run"
    chmod +x "${rc_dir}/${name}/run"
    if [[ -n "$finish_body" ]]; then
        printf '%s\n' "$finish_body" > "${rc_dir}/${name}/finish"
        chmod +x "${rc_dir}/${name}/finish"
    fi
}

# Add a oneshot service to a fixture s6-rc.d tree.
add_oneshot() {
    local rc_dir=$1 name=$2 up_body=$3 down_body=${4:-}
    mkdir -p "${rc_dir}/${name}/dependencies.d"
    printf 'oneshot\n' > "${rc_dir}/${name}/type"
    printf '%s\n' "$up_body" > "${rc_dir}/${name}/up"
    chmod +x "${rc_dir}/${name}/up"
    if [[ -n "$down_body" ]]; then
        printf '%s\n' "$down_body" > "${rc_dir}/${name}/down"
        chmod +x "${rc_dir}/${name}/down"
    fi
}

# Add a dependency edge: svc depends on dep.
add_dep() {
    local rc_dir=$1 svc=$2 dep=$3
    mkdir -p "${rc_dir}/${svc}/dependencies.d"
    : > "${rc_dir}/${svc}/dependencies.d/${dep}"
}

# Register a service in a bundle's contents.d.
in_bundle() {
    local rc_dir=$1 bundle=$2 svc=$3
    : > "${rc_dir}/${bundle}/contents.d/${svc}"
}

test_startup_failure_stops_started_services() {
    local fx rc_dir pidfile out rc pid
    fx=$(new_fixture startup_failure)
    rc_dir="${fx}/s6-rc.d"
    pidfile="${fx}/svc.pid"

    # svc-a is ordered before zz-oneshot, so it is already running when the
    # oneshot fails; the supervisor must not leave it behind.
    add_longrun "$rc_dir" svc-a "#!/bin/sh
echo \$\$ > '$pidfile'
exec sleep 30"
    add_oneshot "$rc_dir" zz-oneshot "#!/bin/sh
exit 1"
    in_bundle "$rc_dir" user svc-a
    in_bundle "$rc_dir" user zz-oneshot

    rc=0
    out=$(S6_RC_DIR="$rc_dir" S6_SUPERVISOR_STOP_GRACE=1 \
        "$SUP" -- sh -c 'sleep 30' 2>&1) || rc=$?

    assert_eq "startup_failure: exit 1" "1" "$rc"
    assert_contains "startup_failure: diagnostic" "$out" "zz-oneshot"
    pid=$(cat "$pidfile" 2>/dev/null || echo 0)
    check "startup_failure: started service was reaped" test -n "$pid"
    if [[ "${pid:-0}" -gt 0 ]] && kill -0 "$pid" 2>/dev/null; then
        nok "startup_failure: svc-a (pid $pid) is still running after the supervisor exited"
        kill -9 "$pid" 2>/dev/null || true
    else
        ok "startup_failure: no orphaned service left behind"
    fi
}

test_bundle_and_dependency_ordering() {
    local fx rc_dir order_log
    fx=$(new_fixture ordering)
    rc_dir="${fx}/s6-rc.d"
    order_log="${fx}/order.log"

    add_longrun "$rc_dir" svc-a "#!/bin/sh
echo svc-a >> '$order_log'
exec sleep 30"
    add_longrun "$rc_dir" svc-b "#!/bin/sh
echo svc-b >> '$order_log'
exec sleep 30"
    add_longrun "$rc_dir" svc-c "#!/bin/sh
echo svc-c >> '$order_log'
exec sleep 30"
    add_dep "$rc_dir" svc-c svc-b
    add_dep "$rc_dir" svc-b svc-a
    add_dep "$rc_dir" svc-a base
    in_bundle "$rc_dir" user svc-c

    local rc=0
    S6_RC_DIR="$rc_dir" S6_SUPERVISOR_STOP_GRACE=1 \
        "$SUP" -- sh -c 'sleep 0.2' 2>"${fx}/sup.err" || rc=$?

    assert_eq "ordering: exit 0" "0" "$rc"
    local start_order
    start_order=$(grep -oE 'started svc-[abc]' "${fx}/sup.err" || true)
    assert_eq "ordering: strict svc-a,svc-b,svc-c" $'started svc-a\nstarted svc-b\nstarted svc-c' "$start_order"
}

test_oneshot_before_dependent() {
    local fx rc_dir marker seen
    fx=$(new_fixture oneshot_ok)
    rc_dir="${fx}/s6-rc.d"
    marker="${fx}/ready"
    seen="${fx}/seen"

    add_oneshot "$rc_dir" oneshot-init "#!/bin/sh
sleep 0.2
: > '$marker'"
    add_longrun "$rc_dir" svc-app "#!/bin/sh
if [ -f '$marker' ]; then echo yes > '$seen'; else echo no > '$seen'; fi
exec sleep 30"
    add_dep "$rc_dir" svc-app oneshot-init
    in_bundle "$rc_dir" user svc-app

    local rc=0
    S6_RC_DIR="$rc_dir" S6_SUPERVISOR_STOP_GRACE=1 \
        "$SUP" -- sh -c 'sleep 0.2' 2>"${fx}/sup.err" || rc=$?

    assert_eq "oneshot_ok: exit 0" "0" "$rc"
    assert_eq "oneshot_ok: svc-app saw marker" "yes" "$(cat "$seen" 2>/dev/null || true)"
}

test_oneshot_failure() {
    local fx rc_dir app_started
    fx=$(new_fixture oneshot_fail)
    rc_dir="${fx}/s6-rc.d"
    app_started="${fx}/started"

    add_oneshot "$rc_dir" oneshot-bad "#!/bin/sh
exit 1"
    add_longrun "$rc_dir" svc-app "#!/bin/sh
: > '$app_started'
exec sleep 30"
    add_dep "$rc_dir" svc-app oneshot-bad
    in_bundle "$rc_dir" user svc-app

    local rc=0 out
    out=$(S6_RC_DIR="$rc_dir" "$SUP" -- sh -c 'exit 0' 2>&1) || rc=$?

    assert_eq "oneshot_fail: exit 1" "1" "$rc"
    assert_contains "oneshot_fail: diagnostic" "$out" "oneshot-bad"
    check "oneshot_fail: svc-app never started" test ! -e "$app_started"
}

test_cycle_and_unknown_dep() {
    local fx rc_dir out rc

    # Cycle: svc-a <-> svc-b
    fx=$(new_fixture cycle)
    rc_dir="${fx}/s6-rc.d"
    add_longrun "$rc_dir" svc-a "#!/bin/sh
exec sleep 10"
    add_longrun "$rc_dir" svc-b "#!/bin/sh
exec sleep 10"
    add_dep "$rc_dir" svc-a svc-b
    add_dep "$rc_dir" svc-b svc-a
    in_bundle "$rc_dir" user svc-a

    rc=0
    out=$(S6_RC_DIR="$rc_dir" "$SUP" -- sh -c 'exit 0' 2>&1) || rc=$?
    assert_eq "cycle: exit 1" "1" "$rc"
    assert_contains "cycle: diagnostic" "$out" "cycle"

    # Unknown dependency: svc-x -> nonexistent
    fx=$(new_fixture unknown_dep)
    rc_dir="${fx}/s6-rc.d"
    add_longrun "$rc_dir" svc-x "#!/bin/sh
exec sleep 10"
    add_dep "$rc_dir" svc-x nonexistent
    in_bundle "$rc_dir" user svc-x

    rc=0
    out=$(S6_RC_DIR="$rc_dir" "$SUP" -- sh -c 'exit 0' 2>&1) || rc=$?
    assert_eq "unknown_dep: exit 1" "1" "$rc"
    assert_contains "unknown_dep: diagnostic" "$out" "nonexistent"
}

test_crash_backoff_and_cap() {
    local fx rc_dir attempts_file
    fx=$(new_fixture crash_cap)
    rc_dir="${fx}/s6-rc.d"
    attempts_file="${fx}/attempts"

    add_longrun "$rc_dir" svc-crash "#!/bin/sh
date +%s >> '$attempts_file'
exit 1"
    in_bundle "$rc_dir" user svc-crash

    S6_RC_DIR="$rc_dir" \
        S6_SUPERVISOR_RESTART_DELAY=1 \
        S6_SUPERVISOR_RESTART_MAX_DELAY=4 \
        S6_SUPERVISOR_MAX_CRASHES=3 \
        "$SUP" -- sh -c 'sleep 4' 2>"${fx}/sup.err"
    local rc=$?

    assert_eq "crash_cap: MAIN_CMD exit 0" "0" "$rc"
    local count
    count=$(wc -l < "$attempts_file" 2>/dev/null || echo 0)
    assert_eq "crash_cap: stopped after 3 attempts" "3" "$count"
    assert_contains "crash_cap: logged cap" "$(cat "${fx}/sup.err")" "crash-loop cap reached"
}

test_finish_125_permanent_stop() {
    local fx rc_dir run_count finish_args
    fx=$(new_fixture finish125)
    rc_dir="${fx}/s6-rc.d"
    run_count="${fx}/runs"
    finish_args="${fx}/finish_args"

    add_longrun "$rc_dir" svc-disabled "#!/bin/sh
echo x >> '$run_count'
exit 0" "#!/bin/sh
echo \"\$1 \$2 \$3 \$4\" > '$finish_args'
exit 125"
    in_bundle "$rc_dir" user svc-disabled

    local rc=0
    S6_RC_DIR="$rc_dir" S6_SUPERVISOR_RESTART_DELAY=1 \
        "$SUP" -- sh -c 'sleep 1.5' 2>"${fx}/sup.err" || rc=$?

    assert_eq "finish125: exit 0" "0" "$rc"
    assert_eq "finish125: ran once" "1" "$(wc -l < "$run_count")"
    local args_line
    args_line=$(cat "$finish_args" 2>/dev/null || true)
    assert_contains "finish125: args prefix" "$args_line" "0 0 svc-disabled "
    assert_contains "finish125: logged permanent stop" "$(cat "${fx}/sup.err")" "permanent stop"
}

test_timeout_finish_zero() {
    local fx rc_dir marker
    fx=$(new_fixture timeout_finish)
    rc_dir="${fx}/s6-rc.d"
    marker="${fx}/finish_done"

    add_longrun "$rc_dir" svc-slow-finish "#!/bin/sh
trap 'exit 0' TERM
while :; do sleep 0.1; done" "#!/bin/sh
sleep 1.5
: > '$marker'"
    printf '0\n' > "${rc_dir}/svc-slow-finish/timeout-finish"
    in_bundle "$rc_dir" user svc-slow-finish

    local rc=0
    S6_RC_DIR="$rc_dir" S6_SUPERVISOR_FINISH_TIMEOUT=1 S6_SUPERVISOR_STOP_GRACE=1 \
        "$SUP" -- sh -c 'sleep 0.2' 2>"${fx}/sup.err" || rc=$?

    assert_eq "timeout_finish_0: exit 0" "0" "$rc"
    check "timeout_finish_0: finish marker written" test -f "$marker"
}

test_sigterm_reverse_shutdown_and_sigkill() {
    local fx rc_dir stop_log finish_log sup_pid
    fx=$(new_fixture sigterm_shutdown)
    rc_dir="${fx}/s6-rc.d"
    stop_log="${fx}/stop.log"
    finish_log="${fx}/finish.log"

    add_longrun "$rc_dir" svc-a "#!/bin/sh
trap 'echo term-a >> \"$stop_log\"; exit 0' TERM
while :; do sleep 0.1; done" "#!/bin/sh
echo finish-a >> '$finish_log'"
    add_longrun "$rc_dir" svc-b "#!/bin/sh
trap 'echo term-b >> \"$stop_log\"; exit 0' TERM
while :; do sleep 0.1; done" "#!/bin/sh
echo finish-b >> '$finish_log'"
    add_dep "$rc_dir" svc-b svc-a

    add_longrun "$rc_dir" svc-stubborn "#!/bin/sh
trap '' TERM
while :; do sleep 0.1; done" "#!/bin/sh
echo finish-stubborn >> '$finish_log'"

    in_bundle "$rc_dir" user svc-b
    in_bundle "$rc_dir" user svc-stubborn

    S6_RC_DIR="$rc_dir" S6_SUPERVISOR_STOP_GRACE=1 \
        "$SUP" -- sh -c 'sleep 30' 2>"${fx}/sup.err" &
    sup_pid=$!

    check "sigterm: services started" wait_for 5 grep -q "started main command" "${fx}/sup.err"
    kill -TERM "$sup_pid"
    local rc=0
    wait "$sup_pid" || rc=$?

    assert_eq "sigterm: exit 143" "143" "$rc"
    assert_eq "sigterm: reverse stop order" $'term-b\nterm-a' "$(cat "$stop_log" 2>/dev/null || true)"
    local fin
    fin=$(cat "$finish_log" 2>/dev/null || true)
    assert_contains "sigterm: finish-a ran" "$fin" "finish-a"
    assert_contains "sigterm: finish-b ran" "$fin" "finish-b"
    assert_contains "sigterm: finish-stubborn ran" "$fin" "finish-stubborn"
}

test_main_cmd_exit_and_clean_stdout() {
    local fx rc_dir out rc
    fx=$(new_fixture main_exit)
    rc_dir="${fx}/s6-rc.d"

    add_longrun "$rc_dir" svc-bg "#!/bin/sh
echo noisy-service-stdout
exec sleep 10"
    in_bundle "$rc_dir" user svc-bg

    rc=0
    out=$(S6_RC_DIR="$rc_dir" S6_SUPERVISOR_STOP_GRACE=1 \
        "$SUP" -- sh -c 'printf "clean-main-output\n"; exit 0' 2>"${fx}/sup.err") || rc=$?
    assert_eq "main_exit_0: exit 0" "0" "$rc"
    assert_eq "main_exit_0: byte-clean stdout" "clean-main-output" "$out"

    rc=0
    out=$(S6_RC_DIR="$rc_dir" S6_SUPERVISOR_STOP_GRACE=1 \
        "$SUP" -- sh -c 'printf "exit42\n"; exit 42' 2>"${fx}/sup2.err") || rc=$?
    assert_eq "main_exit_42: exit 42" "42" "$rc"
    assert_eq "main_exit_42: byte-clean stdout" "exit42" "$out"
}

test_with_contenv_and_setuidgid_tolerance() {
    local fx rc_dir shim_dir marker me
    fx=$(new_fixture shims)
    rc_dir="${fx}/s6-rc.d"
    shim_dir="${fx}/bin"
    marker="${fx}/shim_ok"
    me=$(id -un)
    mkdir -p "$shim_dir"

    cat > "${shim_dir}/s6-setuidgid" <<'SHIM'
#!/bin/sh
if [ "$#" -lt 2 ]; then exit 111; fi
target_uid=$(id -u "$1" 2>/dev/null) || exit 111
current_uid=$(id -u)
if [ "$target_uid" != "$current_uid" ]; then exit 111; fi
shift
exec "$@"
SHIM
    chmod +x "${shim_dir}/s6-setuidgid"

    add_longrun "$rc_dir" svc-s6 "#!/command/with-contenv bash
exec s6-setuidgid '$me' sh -c 'echo ok > \"$marker\"; exec sleep 10'"
    in_bundle "$rc_dir" user svc-s6

    local rc=0
    PATH="${shim_dir}:${PATH}" S6_RC_DIR="$rc_dir" S6_SUPERVISOR_STOP_GRACE=1 \
        "$SUP" -- sh -c 'sleep 0.3' 2>"${fx}/sup.err" || rc=$?

    assert_eq "shims: exit 0" "0" "$rc"
    assert_eq "shims: service ran via with-contenv and s6-setuidgid" "ok" "$(cat "$marker" 2>/dev/null || true)"
}

test_main_hermes_skip_and_user2() {
    local fx rc_dir log_file
    fx=$(new_fixture user2)
    rc_dir="${fx}/s6-rc.d"
    log_file="${fx}/order.log"

    add_longrun "$rc_dir" main-hermes "#!/bin/sh
echo main-hermes >> '$log_file'
exec sleep 10"
    add_longrun "$rc_dir" svc-a "#!/bin/sh
echo svc-a >> '$log_file'
exec sleep 10"
    add_longrun "$rc_dir" svc-u2 "#!/bin/sh
echo svc-u2 >> '$log_file'
exec sleep 10"

    in_bundle "$rc_dir" user main-hermes
    in_bundle "$rc_dir" user svc-a
    add_bundle "$rc_dir" user2 svc-u2

    local rc=0
    S6_RC_DIR="$rc_dir" S6_SUPERVISOR_STOP_GRACE=1 \
        "$SUP" -- sh -c 'sleep 0.2' 2>"${fx}/sup.err" || rc=$?

    assert_eq "user2: exit 0" "0" "$rc"
    local u2_order
    u2_order=$(grep -oE 'started svc-(a|u2)' "${fx}/sup.err" || true)
    assert_eq "user2: main-hermes skipped and svc-u2 after svc-a" $'started svc-a\nstarted svc-u2' "$u2_order"
    assert_contains "user2: main-hermes skip logged" "$(cat "${fx}/sup.err")" "skipping main-hermes"

    # Empty user2 bundle is a no-op
    rm -f "${rc_dir}/user2/contents.d/svc-u2"
    : > "$log_file"
    rc=0
    S6_RC_DIR="$rc_dir" S6_SUPERVISOR_STOP_GRACE=1 \
        "$SUP" -- sh -c 'sleep 0.2' 2>"${fx}/sup2.err" || rc=$?
    assert_eq "user2_empty: exit 0" "0" "$rc"
    assert_eq "user2_empty: only svc-a ran" "svc-a" "$(cat "$log_file")"
}

test_readonly_s6_rc_dir() {
    local fx rc_dir marker
    fx=$(new_fixture ro_rc)
    rc_dir="${fx}/s6-rc.d"
    marker="${fx}/ran"

    add_longrun "$rc_dir" svc-ro "#!/bin/sh
echo ok > '$marker'
exec sleep 10"
    in_bundle "$rc_dir" user svc-ro
    chmod -R a-w "$rc_dir"

    local rc=0
    S6_RC_DIR="$rc_dir" S6_SUPERVISOR_STOP_GRACE=1 \
        "$SUP" -- sh -c 'sleep 0.2' 2>"${fx}/sup.err" || rc=$?

    assert_eq "readonly: exit 0" "0" "$rc"
    assert_eq "readonly: service ran" "ok" "$(cat "$marker" 2>/dev/null || true)"
}

test_bundle_and_dependency_ordering
test_oneshot_before_dependent
test_oneshot_failure
test_cycle_and_unknown_dep
test_crash_backoff_and_cap
test_finish_125_permanent_stop
test_timeout_finish_zero
test_sigterm_reverse_shutdown_and_sigkill
test_main_cmd_exit_and_clean_stdout
test_with_contenv_and_setuidgid_tolerance
test_main_hermes_skip_and_user2
test_readonly_s6_rc_dir
test_startup_failure_stops_started_services

finish
