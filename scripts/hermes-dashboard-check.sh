#!/usr/bin/env bash
set -euo pipefail

if [[ -r "$HOME/.hermes/.env" ]]; then
    set -a
    # shellcheck disable=SC1091
    source "$HOME/.hermes/.env"
    set +a
fi

if [[ "${HERMES_DASHBOARD_ENABLED:-1}" == "0" ]]; then
    echo "hermes-dashboard: disabled by HERMES_DASHBOARD_ENABLED=0" >&2
    exit 1
fi

host="${HERMES_DASHBOARD_HOST:-0.0.0.0}"
case "$host" in
    127.0.0.1|localhost|::1)
        exit 0
        ;;
esac

if [[ -n "${HERMES_DASHBOARD_SESSION_TOKEN:-}" || -n "${HERMES_DASHBOARD_OAUTH_CLIENT_ID:-}" ]]; then
    exit 0
fi

if [[ -n "${HERMES_DASHBOARD_BASIC_AUTH_USERNAME:-}" ]] &&
   [[ -n "${HERMES_DASHBOARD_BASIC_AUTH_PASSWORD_HASH:-}" || -n "${HERMES_DASHBOARD_BASIC_AUTH_PASSWORD:-}" ]]; then
    exit 0
fi

echo "hermes-dashboard: refusing non-loopback bind (${host}) without auth; set HERMES_DASHBOARD_SESSION_TOKEN or HERMES_DASHBOARD_BASIC_AUTH_* in .env" >&2
exit 1
