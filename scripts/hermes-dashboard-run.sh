#!/usr/bin/env bash
set -euo pipefail

if [[ -r "$HOME/.hermes/.env" ]]; then
    set -a
    # shellcheck disable=SC1091
    source "$HOME/.hermes/.env"
    set +a
fi

exec "$HOME/.local/bin/hermes" dashboard \
    --host "${HERMES_DASHBOARD_HOST:-0.0.0.0}" \
    --port "${HERMES_DASHBOARD_PORT:-9119}" \
    --no-open "$@"
