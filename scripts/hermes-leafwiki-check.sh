#!/usr/bin/env bash
set -euo pipefail

if [[ -r "$HOME/.hermes/.env" ]]; then
    set -a
    # shellcheck disable=SC1091
    source "$HOME/.hermes/.env"
    set +a
fi

data_dir="${LEAFWIKI_DATA_DIR-$HOME/.hermes/leafwiki}"
if [[ -z "$data_dir" ]]; then
    echo "hermes-leafwiki: LEAFWIKI_DATA_DIR is empty; keeping leafwiki inactive" >&2
    exit 1
fi

if [[ "$(id -u)" -eq 0 ]]; then
    install -d -m 0755 -o hermes -g hermes "$data_dir"
else
    install -d -m 0755 "$data_dir"
fi
