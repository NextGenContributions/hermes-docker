#!/usr/bin/env bash
# hermes-supervisor.sh — unprivileged longrun supervisor for the thin image.
#
# Adapted from the legacy branch's s6-supervisor.sh (which mimicked
# s6-overlay: parse service bundles, run oneshots, respawn longruns with
# backoff), reduced to what `main` needs: a directory of services, each an
# executable `run` script, optionally a `finish` script (exit 125 from
# finish = permanent stop, never respawn) and an empty `main` marker file.
#
# Why this shape:
#   - No root, no /init: OpenShell (or Docker) owns PID 1 and lifecycle;
#     this runs unprivileged as the workload's foreground process.
#   - Every service in the sandbox (gateway, dashboard, leafwiki, resync,
#     future sidecars) gets the same self-recovery: crash -> backoff ->
#     respawn, giving up after MAX_CRASHES inside CRASH_WINDOW.
#   - The `main` service (the gateway) failing permanently shuts the
#     supervisor down non-zero so the outer runtime sees a real failure
#     instead of a silent zombie. A non-main service giving up is logged
#     and the rest keep running.
#   - persistent-sync is deliberately NOT a service: the whole Hermes home
#     (/home/hermes, incl. .hermes) is a mounted volume in both Docker
#     Compose and OpenShell sandboxes, so there is no local-disk copy to
#     rclone-sync to persistent storage (that was a legacy Fly/ECS need).
#
# Env knobs (defaults preserve legacy behaviour):
#   HERMES_SUPERVISOR_RESTART_DELAY=1        first respawn delay (s)
#   HERMES_SUPERVISOR_RESTART_MAX_DELAY=30   backoff ceiling (s)
#   HERMES_SUPERVISOR_MAX_CRASHES=5          give up after this many
#   HERMES_SUPERVISOR_CRASH_WINDOW=60        crashes inside this window (s)
#   HERMES_SUPERVISOR_STOP_GRACE=5           TERM -> KILL grace (s)
set -Eeuo pipefail

SERVICES_DIR="${1:?usage: hermes-supervisor.sh <services-dir>}"
RESTART_DELAY="${HERMES_SUPERVISOR_RESTART_DELAY:-1}"
RESTART_MAX_DELAY="${HERMES_SUPERVISOR_RESTART_MAX_DELAY:-30}"
MAX_CRASHES="${HERMES_SUPERVISOR_MAX_CRASHES:-5}"
CRASH_WINDOW="${HERMES_SUPERVISOR_CRASH_WINDOW:-60}"
STOP_GRACE="${HERMES_SUPERVISOR_STOP_GRACE:-5}"

log() { printf '[hermes-supervisor] %s\n' "$*" >&2; }

[[ -d "$SERVICES_DIR" ]] || { log "ERROR: services dir '$SERVICES_DIR' not found"; exit 1; }

declare -A SVC_PID=() SVC_START=() SVC_CRASHES=() SVC_NEXT=() SVC_STATE=() SVC_MAIN=()
declare -a ORDERED=()
SHUTTING_DOWN=0
FINAL_EXIT=0
TICKER_PID=0

resolve_services() {
    local d
    for d in "$SERVICES_DIR"/*/; do
        [[ -d "$d" ]] || continue
        local name
        name="$(basename "$d")"
        if [[ ! -x "$d/run" ]]; then
            log "skipping $name: no executable run script"
            continue
        fi
        ORDERED+=("$name")
        SVC_STATE["$name"]="pending"
        SVC_CRASHES["$name"]=0
        SVC_PID["$name"]=0
        if [[ -f "$d/main" ]]; then
            SVC_MAIN["$name"]=1
        fi
    done
    (( ${#ORDERED[@]} > 0 )) || { log "ERROR: no services found in $SERVICES_DIR"; exit 1; }
    log "supervising: ${ORDERED[*]}"
}

start_service() {
    local name="$1" pid
    export HERMES_SERVICE_NAME="$name"
    if command -v setsid >/dev/null 2>&1; then
        setsid "$SERVICES_DIR/$name/run" </dev/null &
    else
        "$SERVICES_DIR/$name/run" </dev/null &
    fi
    pid=$!
    SVC_PID["$name"]=$pid
    SVC_START["$name"]=$SECONDS
    SVC_STATE["$name"]="running"
    log "started $name (pid $pid)"
}

stop_service() {
    local name="$1" pid="${SVC_PID[$1]:-0}" waited=0
    [[ "$pid" -gt 0 ]] || return 0
    kill -0 "$pid" 2>/dev/null || return 0
    kill -TERM "$pid" 2>/dev/null || true
    while kill -0 "$pid" 2>/dev/null && (( waited < STOP_GRACE * 10 )); do
        sleep 0.1
        waited=$((waited + 1))
    done
    if kill -0 "$pid" 2>/dev/null; then
        log "killing $name (pid $pid) after grace"
        kill -KILL "$pid" 2>/dev/null || true
    fi
    wait "$pid" 2>/dev/null || true
    SVC_PID["$name"]=0
}

run_finish() {
    local name="$1" rc="$2" frc=0
    if [[ -x "$SERVICES_DIR/$name/finish" ]]; then
        "$SERVICES_DIR/$name/finish" "$rc" || frc=$?
        if (( frc == 125 )); then
            SVC_STATE["$name"]="disabled"
            log "$name: finish exited 125; permanent stop"
            return 125
        elif (( frc != 0 )); then
            log "$name: finish exited $frc"
        fi
    fi
    return 0
}

handle_exit() {
    local name="$1" rc="$2" uptime crashes delay
    SVC_PID["$name"]=0
    if (( SHUTTING_DOWN )); then
        return 0
    fi
    run_finish "$name" "$rc" || {
        note_permanent "$name" "$rc"
        return 0
    }

    uptime=$(( SECONDS - ${SVC_START[$name]:-SECONDS} ))
    if (( uptime >= CRASH_WINDOW )); then
        SVC_CRASHES["$name"]=0
    else
        SVC_CRASHES["$name"]=$(( ${SVC_CRASHES[$name]:-0} + 1 ))
    fi
    crashes="${SVC_CRASHES[$name]}"

    if (( crashes >= MAX_CRASHES )); then
        SVC_STATE["$name"]="failed"
        log "$name: crash-loop cap reached (${crashes} crashes in ${CRASH_WINDOW}s); giving up"
        note_permanent "$name" "$rc"
        return 0
    fi

    if (( crashes <= 1 )); then
        delay="$RESTART_DELAY"
    else
        delay=$(( RESTART_DELAY << (crashes - 1) ))
    fi
    (( delay > RESTART_MAX_DELAY )) && delay="$RESTART_MAX_DELAY"
    SVC_NEXT["$name"]=$(( SECONDS + delay ))
    SVC_STATE["$name"]="backoff"
    log "$name: exited ($rc); restarting in ${delay}s"
}

note_permanent() {
    local name="$1" rc="$2"
    if [[ -n "${SVC_MAIN[$name]:-}" ]]; then
        log "$name is the main service; shutting down"
        FINAL_EXIT="$rc"
        (( FINAL_EXIT == 0 )) && FINAL_EXIT=1
        SHUTTING_DOWN=1
    fi
}

# shellcheck disable=SC2317
on_signal() {
    local sig="$1"
    case "$sig" in
        TERM) FINAL_EXIT=143 ;;
        INT)  FINAL_EXIT=130 ;;
    esac
    SHUTTING_DOWN=1
    log "received SIG$sig; shutting down"
}

shutdown() {
    SHUTTING_DOWN=1
    if (( TICKER_PID > 0 )); then
        kill "$TICKER_PID" 2>/dev/null || true
        wait "$TICKER_PID" 2>/dev/null || true
        TICKER_PID=0
    fi
    local name
    for name in "${ORDERED[@]}"; do
        stop_service "$name"
    done
    wait 2>/dev/null || true
    log "shutdown complete (exit $FINAL_EXIT)"
}

main() {
    trap 'on_signal TERM' TERM
    trap 'on_signal INT' INT
    trap shutdown EXIT

    resolve_services
    local name
    for name in "${ORDERED[@]}"; do
        start_service "$name"
    done

    sleep 0.5 &
    TICKER_PID=$!

    while (( ! SHUTTING_DOWN )); do
        wait -n 2>/dev/null || true
        (( ! SHUTTING_DOWN )) && (( TICKER_PID > 0 )) && ! kill -0 "$TICKER_PID" 2>/dev/null && {
            wait "$TICKER_PID" 2>/dev/null || true
            sleep 0.5 &
            TICKER_PID=$!
        }

        for name in "${ORDERED[@]}"; do
            case "${SVC_STATE[$name]:-}" in
                running)
                    local pid="${SVC_PID[$name]:-0}"
                    if (( pid > 0 )) && ! kill -0 "$pid" 2>/dev/null; then
                        local rc=0
                        wait "$pid" 2>/dev/null || rc=$?
                        # setsid children are not our direct job table if
                        # double-forked; a missing wait rc degrades to 0,
                        # exit detection above is the respawn trigger.
                        handle_exit "$name" "$rc"
                    fi
                    ;;
                backoff)
                    if (( SECONDS >= ${SVC_NEXT[$name]:-0} )); then
                        start_service "$name"
                    fi
                    ;;
            esac
        done

        # Nothing running, nothing pending, and no shutdown in progress:
        # every non-main service gave up — that is a failed sandbox.
        if (( ! SHUTTING_DOWN )); then
            local alive=0
            for name in "${ORDERED[@]}"; do
                case "${SVC_STATE[$name]:-}" in
                    running|backoff|pending) alive=1 ;;
                esac
            done
            if (( alive == 0 )); then
                log "no live services remain; exiting"
                FINAL_EXIT=1
                break
            fi
        fi
    done

    shutdown
    trap - EXIT
    exit "$FINAL_EXIT"
}

main "$@"
