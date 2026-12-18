#!/usr/bin/env bash
set -euo pipefail

write_env_bridge() {
    local target="/run/hermes-container.env"
    if [[ ! -w /run ]]; then
        mkdir -p "${HOME:-/home/hermes}/.hermes"
        target="${HOME:-/home/hermes}/.hermes/.container-env"
    fi

    # Bridge container environment variables via tmpfs (or ~/.hermes/.container-env
    # when /run is not writable) so secrets never touch the image.
    umask 027
    : > "$target"
    while IFS= read -r -d '' entry; do
        key="${entry%%=*}"
        val="${entry#*=}"
        case "$key" in
            HOME|USER|LOGNAME|PATH|PWD|OLDPWD|SHLVL|_|HOSTNAME|TERM|'') continue ;;
        esac
        if [[ "$val" == *$'\n'* ]]; then
            continue
        fi
        printf '%s=%s\n' "$key" "$val" >> "$target"
    done < <(env -0)

    if [[ "$(id -u)" -eq 0 && "$target" == /run/* ]]; then
        chown root:hermes "$target"
        chmod 0640 "$target"
    else
        chmod 0600 "$target"
    fi

    printf '%s\n' "$target"
}

ensure_hermes_home() {
    # Ensure /home/hermes exists and is owned by UID 1000 (e.g., fresh host bind mount).
    if [[ ! -d /home/hermes ]]; then
        mkdir -p /home/hermes
    fi
    if [[ "$(stat -c '%u' /home/hermes)" != "1000" ]]; then
        chown hermes:hermes /home/hermes
    fi
    for skel in /etc/skel/.bash_logout /etc/skel/.bash_profile /etc/skel/.bashrc; do
        base="$(basename "$skel")"
        if [[ -f "$skel" && ! -e "/home/hermes/$base" ]]; then
            cp -a "$skel" "/home/hermes/$base"
            chown hermes:hermes "/home/hermes/$base"
        fi
    done
}

script_dir() {
    local d
    d="$(dirname "$0")"
    (cd "$d" 2>/dev/null && pwd) || echo "$d"
}

# Re-sync OpenShell credential placeholders into .env files (legacy design,
# restored): shared keys -> main + every profile; PROFILE_<NAME>_* ->
# that profile only, prefix stripped; PROFILE_DEFAULT_* -> main. Runs before
# any workload reads .env, and again on every supervisor respawn (the
# supervised child re-enters this entrypoint). Non-fatal on failure.
sync_env_placeholders() {
    local home="${HERMES_HOME:-${HOME:-/home/hermes}/.hermes}"
    local script
    script="$(script_dir)/hermes-sync-env.py"
    [[ -f "$script" ]] || script="/usr/local/bin/hermes-sync-env.py"
    [[ -f "$script" ]] || return 0
    local py="" cand
    if command -v python3 >/dev/null 2>&1; then
        py="$(command -v python3)"
    else
        for cand in "${HOME:-/home/hermes}"/.hermes/tools/python*/bin/python3 \
                    "${HOME:-/home/hermes}"/.local/bin/python3; do
            if [[ -x "$cand" ]]; then py="$cand"; break; fi
        done
    fi
    if [[ -z "$py" ]]; then
        echo "[container-entrypoint] Warning: no python3 found; env sync skipped" >&2
        return 0
    fi
    "$py" "$script" "$home" || echo "[container-entrypoint] Warning: placeholder sync failed" >&2
}

drop_to_hermes() {
    local subcmd="$1"
    shift
    ensure_hermes_home
    write_env_bridge >/dev/null
    export HOME=/home/hermes
    export USER=hermes
    export LOGNAME=hermes
    export PATH="/home/hermes/.local/bin:$PATH"
    cd /home/hermes
    exec setpriv --reuid=1000 --regid=1000 --init-groups "$0" "$subcmd" "$@"
}

if [[ $# -eq 0 ]]; then
    default_home="${HOME:-/home/hermes}"
    if [[ "$(id -u)" -eq 0 ]]; then
        default_home=/home/hermes
    fi
    if [[ ! -f "$default_home/.hermes/.bootstrap-done" ]]; then
        echo "container-entrypoint: bootstrap then gateway" >&2
        "$0" bootstrap
    else
        echo "container-entrypoint: gateway" >&2
    fi
    exec "$0" gateway
fi

cmd="$1"
case "$cmd" in
    bootstrap|gateway|dashboard|leafwiki|resync|supervise)
        shift
        if [[ "$(id -u)" -eq 0 ]]; then
            drop_to_hermes "$cmd" "$@"
        fi
        export HOME="${HOME:-/home/hermes}"
        export USER="${USER:-hermes}"
        export LOGNAME="${LOGNAME:-hermes}"
        export PATH="$HOME/.local/bin:$PATH"
        if [[ ! -r /run/hermes-container.env ]]; then
            write_env_bridge >/dev/null
        fi
        if [[ "$cmd" != "bootstrap" ]]; then
            sync_env_placeholders
        fi
        cd "$HOME"

        case "$cmd" in
            supervise)
                # Single-workload sandbox mode (e.g. OpenShell): one
                # unprivileged supervisor respawns every enabled longrun
                # service with backoff. persistent-sync is intentionally
                # NOT a service: the entire Hermes home is a mounted
                # volume here, so there is no local copy to sync out.
                entrypoint_path="$(readlink -f "$0" 2>/dev/null || echo "$0")"
                sup_script="$(script_dir)/hermes-supervisor.sh"
                [[ -f "$sup_script" ]] || sup_script="/usr/local/bin/hermes-supervisor.sh"
                services_dir="${HERMES_SERVICES_DIR:-}"
                if [[ -z "$services_dir" ]]; then
                    if [[ -w /run ]]; then
                        services_dir="/run/hermes-services"
                    else
                        services_dir="$HOME/.hermes/run/hermes-services"
                    fi
                fi
                rm -rf "$services_dir"
                mkdir -p "$services_dir"
                write_service() {
                    local name="$1" main_flag="$2"; shift 2
                    mkdir -p "$services_dir/$name"
                    {
                        printf '%s\n' '#!/usr/bin/env bash' 'set -euo pipefail' 'export HERMES_DIRECT=1'
                        printf '%s\n' "$@"
                    } > "$services_dir/$name/run"
                    chmod 0755 "$services_dir/$name/run"
                    [[ "$main_flag" == "main" ]] && : > "$services_dir/$name/main"
                    echo "container-entrypoint: supervising $name" >&2
                }
                # Markers live only in the gateway child's env: upstream
                # stays foreground under supervision instead of trying its
                # own s6 handoff, without leaking the marker into
                # operator/dashboard shells.
                write_service gateway main \
                    'export HERMES_S6_SUPERVISED_CHILD=1' \
                    'export HERMES_SUPERVISED_CHILD=1' \
                    "exec \"$entrypoint_path\" gateway"
                dash_check="$(script_dir)/hermes-dashboard-check.sh"
                [[ -x "$dash_check" ]] || dash_check="/usr/local/bin/hermes-dashboard-check.sh"
                if [[ -x "$dash_check" ]] && "$dash_check" >/dev/null 2>&1; then
                    write_service dashboard "" "exec \"$entrypoint_path\" dashboard"
                fi
                leafwiki_check="$(script_dir)/hermes-leafwiki-check.sh"
                [[ -x "$leafwiki_check" ]] || leafwiki_check="/usr/local/bin/hermes-leafwiki-check.sh"
                if [[ -x "$leafwiki_check" ]] && "$leafwiki_check" >/dev/null 2>&1; then
                    write_service leafwiki "" "exec \"$entrypoint_path\" leafwiki"
                    write_service resync "" "exec \"$entrypoint_path\" resync"
                fi
                exec "$sup_script" "$services_dir"
                ;;
            bootstrap)
                exec /usr/local/bin/hermes-bootstrap.sh "$@"
                ;;
            gateway)
                export HERMES_HOME="${HERMES_HOME:-$HOME/.hermes}"
                export HERMES_SUPERVISED_CHILD=1
                if [[ ! -x "$HOME/.local/bin/hermes" ]]; then
                    echo "hermes-gateway: $HOME/.local/bin/hermes not found; run bootstrap first" >&2
                    exit 1
                fi
                exec "$HOME/.local/bin/hermes" gateway run --replace "$@"
                ;;
            dashboard)
                if ! /usr/local/bin/hermes-dashboard-check.sh; then
                    # Deliberately disabled (no auth provider for a 0.0.0.0 bind):
                    # exit 0 so `restart: on-failure` leaves the container stopped
                    # instead of crash-looping.
                    echo "hermes-dashboard: no auth provider configured; staying stopped" >&2
                    exit 0
                fi
                exec /usr/local/bin/hermes-dashboard-run.sh "$@"
                ;;
            leafwiki)
                if ! /usr/local/bin/hermes-leafwiki-check.sh; then
                    echo "hermes-leafwiki: disabled by LEAFWIKI_DATA_DIR; staying stopped" >&2
                    exit 0
                fi
                if [[ -r "$HOME/.hermes/.env" ]]; then
                    set -a
                    # shellcheck disable=SC1091
                    source "$HOME/.hermes/.env"
                    set +a
                fi
                export LEAFWIKI_DATA_DIR="${LEAFWIKI_DATA_DIR-$HOME/.hermes/leafwiki}"
                exec /usr/local/bin/leafwiki "$@"
                ;;
            resync)
                if ! /usr/local/bin/hermes-leafwiki-check.sh; then
                    echo "hermes-leafwiki-resync: leafwiki disabled; staying stopped" >&2
                    exit 0
                fi
                if [[ -r "$HOME/.hermes/.env" ]]; then
                    set -a
                    # shellcheck disable=SC1091
                    source "$HOME/.hermes/.env"
                    set +a
                fi
                freq="${LEAFWIKI_RESYNC_FREQ:-1h}"
                stop_requested=0
                sleep_pid=""
                cleanup() {
                    stop_requested=1
                    if [[ -n "$sleep_pid" ]]; then
                        kill "$sleep_pid" 2>/dev/null || true
                    fi
                }
                trap cleanup TERM INT RTMIN+3
                while [[ "$stop_requested" -eq 0 ]]; do
                    sleep "$freq" &
                    sleep_pid=$!
                    wait "$sleep_pid" || {
                        rc=$?
                        if [[ "$stop_requested" -eq 1 ]]; then
                            exit 0
                        fi
                        exit "$rc"
                    }
                    sleep_pid=""
                    /usr/local/bin/hermes-leafwiki-resync.sh
                done
                ;;
        esac
        ;;
    env)
        shift
        if [[ -r /run/hermes-container.env ]]; then
            cat /run/hermes-container.env
        elif [[ -r "${HOME:-/home/hermes}/.hermes/.container-env" ]]; then
            cat "${HOME:-/home/hermes}/.hermes/.container-env"
        else
            env_file="$(write_env_bridge)"
            cat "$env_file"
        fi
        ;;
    *)
        echo "Usage: $0 {bootstrap|gateway|dashboard|leafwiki|resync|supervise|env}" >&2
        exit 2
        ;;
esac
