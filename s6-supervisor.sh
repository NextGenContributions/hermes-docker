#!/usr/bin/env bash
# Unprivileged s6-rc.d supervisor for non-root containers.
# Parses s6-rc.d bundles/dependencies, runs oneshots, supervises longruns,
# runs MAIN_CMD in the foreground, and tears down in reverse dependency order.
set -Eeuo pipefail

# Prepend image shim directories so s6-setuidgid resolves to our shim, not /command.
export PATH="/usr/local/lib/hermes-supervisor/shims:/usr/local/bin:${PATH}"

S6_RC_DIR="${S6_RC_DIR:-/etc/s6-overlay/s6-rc.d}"
S6_SUPERVISOR_BUNDLES="${S6_SUPERVISOR_BUNDLES:-user user2}"
S6_SUPERVISOR_SKIP="${S6_SUPERVISOR_SKIP:-main-hermes}"
S6_SUPERVISOR_STOP_GRACE="${S6_SUPERVISOR_STOP_GRACE:-5}"
S6_SUPERVISOR_FINISH_TIMEOUT="${S6_SUPERVISOR_FINISH_TIMEOUT:-5}"
S6_SUPERVISOR_RESTART_DELAY="${S6_SUPERVISOR_RESTART_DELAY:-1}"
S6_SUPERVISOR_RESTART_MAX_DELAY="${S6_SUPERVISOR_RESTART_MAX_DELAY:-30}"
S6_SUPERVISOR_MAX_CRASHES="${S6_SUPERVISOR_MAX_CRASHES:-5}"
S6_SUPERVISOR_CRASH_WINDOW="${S6_SUPERVISOR_CRASH_WINDOW:-60}"
S6_SUPERVISOR_LOG_PREFIX="${S6_SUPERVISOR_LOG_PREFIX:-[supervisor]}"

HAS_SETSID=0
command -v setsid >/dev/null 2>&1 && HAS_SETSID=1

HAS_TIMEOUT=0
command -v timeout >/dev/null 2>&1 && HAS_TIMEOUT=1

# Print a lifecycle message to stderr so MAIN_CMD stdout stays clean.
log() {
    printf '%s %s\n' "$S6_SUPERVISOR_LOG_PREFIX" "$*" >&2
}

# Log a fatal error and exit 1.
die() {
    log "ERROR: $*"
    exit 1
}

# Trim leading and trailing whitespace from a string.
trim() {
    local s=$1
    s=${s#"${s%%[![:space:]]*}"}
    s=${s%"${s##*[![:space:]]}"}
    printf '%s' "$s"
}

# Split a space/comma-separated list into a destination array name.
split_list() {
    local raw=$1
    local -n out_ref=$2
    local normalized item
    normalized=${raw//,/ }
    out_ref=()
    for item in $normalized; do
        [[ -n "$item" ]] && out_ref+=("$item")
    done
}

# Return 0 if the name is a known s6-overlay virtual node.
is_virtual_node() {
    case "$1" in
        base|s6rc-oneshot-runner|s6rc-fdholder|fix-attrs) return 0 ;;
        *) return 1 ;;
    esac
}

# List sorted entry basenames in a directory (empty if directory is missing/empty).
list_sorted_entries() {
    local dir=$1
    local -a items=()
    local entry
    [[ -d "$dir" ]] || return 0
    while IFS= read -r -d '' entry; do
        items+=("$(basename "$entry")")
    done < <(find "$dir" -mindepth 1 -maxdepth 1 -print0 2>/dev/null | LC_ALL=C sort -z)
    if (( ${#items[@]} > 0 )); then
        printf '%s\n' "${items[@]}"
    fi
}

# Resolve a script into SCRIPT_CMD, handling #!/command/with-contenv when absent.
resolve_script_cmd() {
    local script=$1
    local first_line=""
    local -a interp=()
    SCRIPT_CMD=("$script")
    if [[ -x /command/with-contenv ]]; then
        return 0
    fi
    IFS= read -r first_line < "$script" || true
    if [[ "$first_line" =~ ^#!/command/with-contenv[[:space:]]+(.+)$ ]]; then
        read -ra interp <<< "${BASH_REMATCH[1]}"
        SCRIPT_CMD=("${interp[@]}" "$script")
    fi
}

# Read an integer file (ms) if present and valid; return 1 otherwise.
read_ms_file() {
    local path=$1
    local val
    [[ -r "$path" ]] || return 1
    val=$(trim "$(cat "$path" 2>/dev/null || true)")
    [[ "$val" =~ ^[0-9]+$ ]] || return 1
    printf '%s' "$val"
}

# Graph & service state globals.
declare -A COLOR=()
declare -A SKIP_MAP=()
declare -A SVC_TYPE=()
declare -A SVC_STATE=()
declare -A SVC_PID=()
declare -A SVC_START_TIME=()
declare -A SVC_CRASHES=()
declare -A SVC_NEXT_START=()
declare -a ORDERED_SERVICES=()
declare -a SCRIPT_CMD=()
declare -a MAIN_CMD=()

MAIN_PID=0
TICKER_PID=0
SHUTTING_DOWN=0
CLEANED_UP=0
SIGNAL_RECEIVED="TERM"
FINAL_EXIT_CODE=0

# 3-colour DFS over s6-rc.d bundles and dependencies.
dfs_visit() {
    local node=$1
    local svc_dir="${S6_RC_DIR}/${node}"
    local state="${COLOR[$node]:-0}"
    local svc_type entry

    if [[ "$state" == "2" ]]; then
        return 0
    fi
    if [[ "$state" == "1" ]]; then
        die "dependency cycle detected involving '$node'"
    fi

    if [[ -n "${SKIP_MAP[$node]:-}" ]]; then
        log "skipping $node"
        COLOR["$node"]=2
        return 0
    fi

    if [[ ! -d "$svc_dir" ]]; then
        if is_virtual_node "$node"; then
            COLOR["$node"]=2
            return 0
        fi
        die "missing service or bundle directory '$svc_dir'"
    fi

    [[ -r "$svc_dir/type" ]] || die "missing type file in '$svc_dir'"
    svc_type=$(trim "$(cat "$svc_dir/type")")
    COLOR["$node"]=1

    case "$svc_type" in
        bundle)
            while IFS= read -r entry; do
                [[ -n "$entry" ]] || continue
                dfs_visit "$entry"
            done < <(list_sorted_entries "$svc_dir/contents.d")
            ;;
        longrun|oneshot)
            SVC_TYPE["$node"]="$svc_type"
            while IFS= read -r entry; do
                [[ -n "$entry" ]] || continue
                dfs_visit "$entry"
            done < <(list_sorted_entries "$svc_dir/dependencies.d")

            if [[ "$svc_type" == "longrun" ]]; then
                [[ -x "$svc_dir/run" ]] || die "missing or non-executable run script in '$svc_dir'"
            else
                [[ -x "$svc_dir/up" ]] || die "missing or non-executable up script in '$svc_dir'"
            fi
            ORDERED_SERVICES+=("$node")
            ;;
        *)
            die "unknown service type '$svc_type' for '$node'"
            ;;
    esac

    COLOR["$node"]=2
}

# Build the ordered service list from S6_SUPERVISOR_BUNDLES.
resolve_services() {
    local -a bundles=() skip_list=()
    local b found_bundle=0

    [[ -d "$S6_RC_DIR" && -r "$S6_RC_DIR" ]] || die "unreadable S6_RC_DIR: $S6_RC_DIR"

    split_list "$S6_SUPERVISOR_SKIP" skip_list
    for b in "${skip_list[@]}"; do
        SKIP_MAP["$b"]=1
    done

    split_list "$S6_SUPERVISOR_BUNDLES" bundles
    for b in "${bundles[@]}"; do
        if [[ ! -d "${S6_RC_DIR}/${b}" ]]; then
            log "bundle '$b' not found; skipping"
            continue
        fi
        found_bundle=1
        dfs_visit "$b"
    done

    (( found_bundle )) || die "none of the requested bundles exist in $S6_RC_DIR ($S6_SUPERVISOR_BUNDLES)"
}

# Return 0 when PID leads its own process group (started via setsid).
leads_own_group() {
    local pid=$1 pgid
    pgid=$(ps -o pgid= -p "$pid" 2>/dev/null | tr -d ' ')
    [[ -n "$pgid" && "$pgid" == "$pid" ]]
}

# Signal a process group only when the PID leads one; otherwise signal the PID.
# The main command is not setsid-isolated (it must keep the container's stdin),
# so signalling "-pid" blindly would hit the wrong group or nothing at all.
signal_proc() {
    local sig=$1 pid=$2
    (( pid > 0 )) || return 0
    if leads_own_group "$pid"; then
        kill "-${sig}" -- "-${pid}" 2>/dev/null || kill "-${sig}" "$pid" 2>/dev/null || true
    else
        kill "-${sig}" "$pid" 2>/dev/null || true
    fi
}

# Wait up to deciseconds for a PID to exit, then SIGKILL and reap.
stop_pid_gracefully() {
    local pid=$1 sig=$2 grace_ds=$3
    local i rc=0
    (( pid > 0 )) || return 0

    if kill -0 "$pid" 2>/dev/null; then
        signal_proc "$sig" "$pid"
        for ((i = 0; i < grace_ds; i++)); do
            kill -0 "$pid" 2>/dev/null || break
            sleep 0.1
        done
        if kill -0 "$pid" 2>/dev/null; then
            signal_proc KILL "$pid"
        fi
    fi

    wait "$pid" 2>/dev/null || rc=$?
    return "$rc"
}

# Run a longrun's finish script with s6 arguments and timeout-finish semantics.
run_finish_script() {
    local name=$1 exit_code=$2 pgid=$3
    local svc_dir="${S6_RC_DIR}/${name}"
    local finish_script="${svc_dir}/finish"
    local arg1 arg2 timeout_ms timeout_s finish_rc=0

    [[ -x "$finish_script" ]] || return 0

    if (( exit_code > 128 )); then
        arg1=256
        arg2=$((exit_code - 128))
    else
        arg1=$exit_code
        arg2=0
    fi

    if timeout_ms=$(read_ms_file "${svc_dir}/timeout-finish"); then
        if (( timeout_ms == 0 )); then
            timeout_s=0
        else
            timeout_s=$(( (timeout_ms + 999) / 1000 ))
        fi
    else
        timeout_s="$S6_SUPERVISOR_FINISH_TIMEOUT"
    fi

    resolve_script_cmd "$finish_script"
    if (( timeout_s > 0 && HAS_TIMEOUT )); then
        timeout "${timeout_s}s" "${SCRIPT_CMD[@]}" "$arg1" "$arg2" "$name" "$pgid" </dev/null >&2 || finish_rc=$?
    else
        "${SCRIPT_CMD[@]}" "$arg1" "$arg2" "$name" "$pgid" </dev/null >&2 || finish_rc=$?
    fi

    if (( finish_rc == 125 )); then
        SVC_STATE["$name"]="disabled"
        log "$name: finish exited 125; permanent stop"
    elif (( finish_rc != 0 )); then
        log "$name: finish exited $finish_rc"
    fi
}

# Start a single longrun service in its own session/process group.
start_longrun() {
    local name=$1
    local run_script="${S6_RC_DIR}/${name}/run"
    local pid

    resolve_script_cmd "$run_script"
    if (( HAS_SETSID )); then
        setsid "${SCRIPT_CMD[@]}" </dev/null >&2 &
    else
        "${SCRIPT_CMD[@]}" </dev/null >&2 &
    fi
    pid=$!
    SVC_PID["$name"]=$pid
    SVC_STATE["$name"]="running"
    SVC_START_TIME["$name"]=$SECONDS
    : "${SVC_CRASHES[$name]:=0}"
    log "started $name (pid $pid)"
}

# Run all oneshots and start all longruns in dependency order.
start_services() {
    local name rc
    for name in "${ORDERED_SERVICES[@]}"; do
        if [[ "${SVC_TYPE[$name]}" == "oneshot" ]]; then
            log "running oneshot $name"
            resolve_script_cmd "${S6_RC_DIR}/${name}/up"
            rc=0
            "${SCRIPT_CMD[@]}" </dev/null >&2 || rc=$?
            (( rc == 0 )) || die "oneshot '$name' failed with exit code $rc"
        else
            start_longrun "$name"
        fi
    done
}

# Handle a longrun exit: run finish, check 125, update backoff or crash-loop cap.
handle_longrun_exit() {
    local name=$1 pid=$2 rc=$3
    local uptime crashes delay

    SVC_PID["$name"]=0
    run_finish_script "$name" "$rc" "$pid"
    if [[ "${SVC_STATE[$name]}" == "disabled" ]]; then
        return 0
    fi

    uptime=$(( SECONDS - SVC_START_TIME["$name"] ))
    if (( uptime >= S6_SUPERVISOR_CRASH_WINDOW )); then
        SVC_CRASHES["$name"]=0
    else
        SVC_CRASHES["$name"]=$(( SVC_CRASHES["$name"] + 1 ))
    fi

    crashes=${SVC_CRASHES["$name"]}
    if (( crashes >= S6_SUPERVISOR_MAX_CRASHES )); then
        SVC_STATE["$name"]="failed"
        log "$name: crash-loop cap reached; giving up"
        return 0
    fi

    if (( crashes <= 1 )); then
        delay=$S6_SUPERVISOR_RESTART_DELAY
    else
        delay=$(( S6_SUPERVISOR_RESTART_DELAY << (crashes - 1) ))
    fi
    if (( delay > S6_SUPERVISOR_RESTART_MAX_DELAY )); then
        delay=$S6_SUPERVISOR_RESTART_MAX_DELAY
    fi

    SVC_NEXT_START["$name"]=$(( SECONDS + delay ))
    SVC_STATE["$name"]="backoff"
    log "$name: exited ($rc); restarting in ${delay}s"
}

# Record incoming termination signal for clean shutdown.
# shellcheck disable=SC2317
on_signal() {
    local sig=$1 code=$2
    if (( SHUTTING_DOWN )); then
        return 0
    fi
    SHUTTING_DOWN=1
    SIGNAL_RECEIVED="$sig"
    FINAL_EXIT_CODE="$code"
    log "received SIG${sig}; shutting down"
}

# Stop MAIN_CMD (if running) and tear down services in reverse dependency order.
# Idempotent: it is called explicitly on the normal path and again from the EXIT
# trap, so a startup failure cannot leave children running behind us.
shutdown() {
    local i name pid rc grace_ds kill_ms
    SHUTTING_DOWN=1
    (( CLEANED_UP )) && return 0
    CLEANED_UP=1

    if (( TICKER_PID > 0 )); then
        kill "$TICKER_PID" 2>/dev/null || true
        wait "$TICKER_PID" 2>/dev/null || true
        TICKER_PID=0
    fi

    if (( MAIN_PID > 0 )); then
        if kill -0 "$MAIN_PID" 2>/dev/null; then
            log "stopping main command (pid $MAIN_PID) with SIG${SIGNAL_RECEIVED}"
            stop_pid_gracefully "$MAIN_PID" "$SIGNAL_RECEIVED" "$(( S6_SUPERVISOR_STOP_GRACE * 10 ))" || true
        else
            wait "$MAIN_PID" 2>/dev/null || true
        fi
        MAIN_PID=0
    fi

    for ((i = ${#ORDERED_SERVICES[@]} - 1; i >= 0; i--)); do
        name=${ORDERED_SERVICES[$i]}
        if [[ "${SVC_TYPE[$name]}" == "oneshot" ]]; then
            if [[ -x "${S6_RC_DIR}/${name}/down" ]]; then
                log "stopping oneshot $name"
                resolve_script_cmd "${S6_RC_DIR}/${name}/down"
                "${SCRIPT_CMD[@]}" </dev/null >&2 || log "$name: down exited $?"
            fi
            continue
        fi

        if [[ "${SVC_STATE[$name]:-}" != "running" ]]; then
            continue
        fi

        pid=${SVC_PID[$name]:-0}
        if kill_ms=$(read_ms_file "${S6_RC_DIR}/${name}/timeout-kill") && (( kill_ms > 0 )); then
            grace_ds=$(( (kill_ms + 99) / 100 ))
        else
            grace_ds=$(( S6_SUPERVISOR_STOP_GRACE * 10 ))
        fi

        log "stopping $name (pid $pid)"
        rc=0
        stop_pid_gracefully "$pid" TERM "$grace_ds" || rc=$?
        SVC_PID["$name"]=0
        SVC_STATE["$name"]="stopped"
        run_finish_script "$name" "$rc" "$pid"
    done

    wait 2>/dev/null || true
    log "shutdown complete (exit $FINAL_EXIT_CODE)"
}

# Start MAIN_CMD preserving stdin/stdout/stderr.
start_main_cmd() {
    local cmd0=${MAIN_CMD[0]}
    if [[ "$cmd0" == */* ]]; then
        [[ -x "$cmd0" ]] || return 1
    else
        command -v "$cmd0" >/dev/null 2>&1 || return 1
    fi

    exec 3<&0
    "${MAIN_CMD[@]}" <&3 3<&- &
    MAIN_PID=$!
    exec 3<&-
    log "started main command '${cmd0}' (pid $MAIN_PID)"
}

# Main supervision loop: reap exited processes, restart backed-off services, watch MAIN_CMD.
supervise_loop() {
    local name pid rc alive_any

    sleep 0.5 &
    TICKER_PID=$!

    while (( ! SHUTTING_DOWN )); do
        wait -n 2>/dev/null || true
        (( ! SHUTTING_DOWN )) || break

        if (( TICKER_PID > 0 )) && ! kill -0 "$TICKER_PID" 2>/dev/null; then
            wait "$TICKER_PID" 2>/dev/null || true
            sleep 0.5 &
            TICKER_PID=$!
        fi

        if (( MAIN_PID > 0 )) && ! kill -0 "$MAIN_PID" 2>/dev/null; then
            rc=0
            wait "$MAIN_PID" 2>/dev/null || rc=$?
            MAIN_PID=0
            FINAL_EXIT_CODE=$rc
            log "main command exited ($rc)"
            break
        fi

        for name in "${ORDERED_SERVICES[@]}"; do
            [[ "${SVC_TYPE[$name]}" == "longrun" ]] || continue
            case "${SVC_STATE[$name]:-}" in
                running)
                    pid=${SVC_PID[$name]:-0}
                    if (( pid > 0 )) && ! kill -0 "$pid" 2>/dev/null; then
                        rc=0
                        wait "$pid" 2>/dev/null || rc=$?
                        handle_longrun_exit "$name" "$pid" "$rc"
                    fi
                    ;;
                backoff)
                    if (( SECONDS >= SVC_NEXT_START[$name] )); then
                        start_longrun "$name"
                    fi
                    ;;
            esac
        done

        # With no main command and no live or pending service there is nothing
        # to wait for; wait -n would return instantly and spin the loop.
        if (( MAIN_PID == 0 )); then
            alive_any=0
            for name in "${ORDERED_SERVICES[@]}"; do
                pid=${SVC_PID[$name]:-0}
                if { (( pid > 0 )) && kill -0 "$pid" 2>/dev/null; } ||
                   [[ "${SVC_STATE[$name]:-}" == "backoff" ]]; then
                    alive_any=1
                    break
                fi
            done
            (( alive_any )) || sleep 0.5
        fi
    done
}

main() {
    if [[ "${1:-}" == "--" ]]; then
        shift
    fi
    MAIN_CMD=("$@")

    trap 'on_signal TERM 143' TERM
    trap 'on_signal INT 130' INT
    trap shutdown EXIT

    resolve_services
    start_services

    if (( ${#MAIN_CMD[@]} > 0 )); then
        if ! start_main_cmd; then
            log "ERROR: failed to spawn main command: ${MAIN_CMD[0]}"
            FINAL_EXIT_CODE=1
            shutdown
            exit 1
        fi
    fi

    supervise_loop
    shutdown
    exit "$FINAL_EXIT_CODE"
}

main "$@"
