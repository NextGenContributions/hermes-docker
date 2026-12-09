#!/usr/bin/env bash
# entrypoint.nonroot.sh
#
# Entrypoint for the non-root Hermes image flavor. Used instead of the base
# image's s6-overlay dispatch, because s6's /init requires root and because
# sandbox runtimes (OpenShell, Fly, --init) own PID 1 themselves.
#
# What it does, in order:
#   1. Make sure the writable Hermes paths exist (safety net for bind mounts).
#   2. Export the pinned browser path when present.
#   3. Run the base image's stage2 bootstrap (config seeding, skills sync).
#   4. Hand over to s6-supervisor, which supervises s6-rc.d services and runs
#      /opt/hermes/docker/main-wrapper.sh as the foreground workload.
set -euo pipefail

LOG_PREFIX="[entrypoint-nonroot]"

# Print a log line to stderr.
log() {
    printf '%s %s\n' "$LOG_PREFIX" "$*" >&2
}

trap 'log "ERROR: aborted at line $LINENO (exit $?)"' ERR

: "${HERMES_HOME:=/opt/data}"
export HOME="${HOME:-$HERMES_HOME}"
export HERMES_HOME
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-$HERMES_HOME/.runtime}"

# Ensure writable Hermes and XDG directories exist.
ensure_writable_dirs() {
    local dir
    for dir in "$HERMES_HOME" "$HERMES_HOME/.cache" "$HERMES_HOME/.config" \
               "$HERMES_HOME/.local/share" "$HERMES_HOME/.local/state" \
               "$XDG_RUNTIME_DIR"; do
        mkdir -p "$dir" 2>/dev/null || log "Warning: cannot create $dir"
    done
    chmod 700 "$XDG_RUNTIME_DIR" 2>/dev/null || true
}

# Publish the pinned Chromium path since s6's /run/s6/container_environment is not used.
export_browser_path() {
    local browser_bin
    # amd64 builds unpack to chrome-linux64/, arm64 builds to chrome-linux/.
    browser_bin="$(find /opt/hermes/tools -maxdepth 3 -path '*/chrome-linux*/chrome' 2>/dev/null | head -n1 || true)"
    if [[ -z "$browser_bin" ]]; then
        log "No pinned Chromium found under /opt/hermes/tools; leaving AGENT_BROWSER_EXECUTABLE_PATH unset"
    fi
    if [[ -n "$browser_bin" && -x "$browser_bin" ]]; then
        export AGENT_BROWSER_EXECUTABLE_PATH="$browser_bin"
        log "AGENT_BROWSER_EXECUTABLE_PATH=$AGENT_BROWSER_EXECUTABLE_PATH"
    fi
}

# Run the base image's stage2 bootstrap, tolerating non-fatal unprivileged warnings.
bootstrap() {
    if [[ -x /opt/hermes/docker/stage2-hook.sh ]]; then
        log "Running stage2 bootstrap as uid $(id -u)"
        # Keep the bootstrap's chatter off stdout: the container command owns
        # stdout, and `docker run <image> --version | ...` must stay parseable.
        /opt/hermes/docker/stage2-hook.sh >&2 || \
            log "Warning: stage2 bootstrap reported a failure; continuing"
    else
        log "No stage2 bootstrap found; skipping"
    fi
}

# Avoid starting a second dashboard service when CMD itself is `dashboard`.
configure_supervisor_skip() {
    local current_skip="${S6_SUPERVISOR_SKIP:-main-hermes}"
    if [[ "${1:-}" == "dashboard" ]]; then
        case ",${current_skip// /,}," in
            *,dashboard,*) ;;
            *) current_skip="${current_skip:+${current_skip},}dashboard" ;;
        esac
    fi
    export S6_SUPERVISOR_SKIP="$current_skip"
}

main() {
    log "Starting as uid=$(id -u) gid=$(id -g) HERMES_HOME=$HERMES_HOME"
    ensure_writable_dirs
    export_browser_path
    bootstrap
    configure_supervisor_skip "$@"
    log "Handing over to s6-supervisor"
    exec /usr/local/bin/s6-supervisor -- /opt/hermes/docker/main-wrapper.sh "$@"
}

main "$@"
