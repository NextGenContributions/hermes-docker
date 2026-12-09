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

cmd="${1:-init}"
case "$cmd" in
    init)
        if [[ $# -gt 0 ]]; then
            shift
        fi
        write_env_bridge >/dev/null
        ensure_hermes_home
        mkdir -p /var/lib/systemd/linger
        touch /var/lib/systemd/linger/hermes
        exec /usr/sbin/init "$@"
        ;;
    -*)
        write_env_bridge >/dev/null
        ensure_hermes_home
        mkdir -p /var/lib/systemd/linger
        touch /var/lib/systemd/linger/hermes
        exec /usr/sbin/init "$@"
        ;;
    bootstrap|gateway|dashboard|leafwiki|resync)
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
        cd "$HOME"

        case "$cmd" in
            bootstrap)
                exec env HERMES_NO_SYSTEMD=1 /usr/local/bin/hermes-bootstrap.sh "$@"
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
                    # instead of crash-looping. systemd mode keeps using the guard's
                    # exit 1 as an ExecCondition.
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
        echo "Usage: $0 {init|bootstrap|gateway|dashboard|leafwiki|resync|env}" >&2
        exit 2
        ;;
esac
